# Nix is the source of truth for OIDC clients: undeclared clients and credential dirs go, declared ones stay, and the apps are restarted only by a rotation.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-oidc-provision";

  nodes.machine =
    { config, ... }:
    {
      imports = [ common ];
      selfhost = {
        users.dana = {
          email = "dana@test.local";
          firstName = "Dana";
          lastName = "Doe";
          groups = [ ];
        };
        auth.oidc.pocket-id.enable = true;
        # A registered service with no app behind it: enough to declare one OIDC client.
        services.probe = {
          port = 9001;
          access.model = "oidc";
          access.oidc.pkce = true;
          access.oidc.systemd.dependentServices = [ "probe-consumer" ];
        };
        # Stands in for config an app reads, rendered with the client id once provisioning minted it.
        runtimeTemplates."probe.env".content = "CLIENT_ID=${config.selfhost.oidcPlaceholder.probe.id}\n";
      };
      # Stands in for the app that reads the client secret.
      systemd.services.probe-consumer = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "/run/current-system/sw/bin/sleep infinity";
      };
    };

  testScript = ''
    import json

    machine.wait_for_unit("pocket-id.service")
    machine.wait_for_unit("pocket-id-provision-base.service")
    machine.wait_for_unit("pocket-id-provision-client-probe.service")

    key = machine.succeed("cat /var/lib/homelab-secrets/pocket-id-api-key").strip()
    api = f"curl -fsS http://127.0.0.1:8094/api/oidc/clients -H 'X-API-KEY: {key}'"

    # PKCE is required, yet the client stays confidential: a public client would get no secret.
    probe = next(c for c in json.loads(machine.succeed(api))["data"] if c["name"] == "probe")
    assert probe["pkceEnabled"] is True, probe
    assert probe["isPublic"] is False, probe
    machine.succeed("test -s /var/lib/homelab-oidc/probe/secret")

    # The template carries the id Pocket-ID actually minted.
    machine.wait_for_unit("homelab-runtime-template-probe.env.service")
    client_id = machine.succeed("cat /var/lib/homelab-oidc/probe/id").strip()
    assert client_id and machine.succeed("cat /run/homelab-secrets/templates/probe.env") == f"CLIENT_ID={client_id}\n"

    def client_names():
        return {c["name"] for c in json.loads(machine.succeed(api))["data"]}

    # A client Nix never declared, as a rename would leave behind, and its credential directory.
    machine.succeed(
        f"{api} -X POST -H 'Content-Type: application/json' "
        f"""-d '{{"name":"renamed-away","callbackURLs":["https://x/cb"],"pkceEnabled":false,"isPublic":false,"isGroupRestricted":false}}'"""
    )
    machine.succeed("mkdir -p /var/lib/homelab-oidc/renamed-away")
    assert "renamed-away" in client_names()

    machine.systemctl("restart pocket-id-provision-base.service")
    machine.wait_for_unit("pocket-id-provision-base.service")

    names = client_names()
    assert "renamed-away" not in names, f"the undeclared client was not deleted: {names}"
    assert "probe" in names, f"the declared client was deleted: {names}"
    machine.fail("test -e /var/lib/homelab-oidc/renamed-away")
    machine.succeed("test -s /var/lib/homelab-oidc/probe/secret")

    with subtest("a field set in the UI survives the update of a declared one"):
        client_api = f"curl -fsS http://127.0.0.1:8094/api/oidc/clients/{probe['id']} -H 'X-API-KEY: {key}' -H 'Content-Type: application/json'"
        edited = json.loads(machine.succeed(client_api)) | {"launchURL": "https://probe.test.local", "callbackURLs": ["https://drift.test.local/cb"]}
        machine.succeed(f"{client_api} -X PUT -d '{json.dumps(edited)}'")
        machine.succeed("systemctl reset-failed pocket-id-provision-client-probe.service && systemctl restart pocket-id-provision-client-probe.service")
        after = json.loads(machine.succeed(client_api))
        assert after["callbackURLs"] != ["https://drift.test.local/cb"], f"the declared callback was not restored: {after}"
        assert after["launchURL"] == "https://probe.test.local", f"the UI's launch URL was reset: {after}"

    with subtest("a user dropped from Nix is disabled; one made in the UI is left alone"):
        users_api = f"curl -fsS http://127.0.0.1:8094/api/users -H 'X-API-KEY: {key}' -H 'Content-Type: application/json'"

        def users():
            return {u["username"]: u for u in json.loads(machine.succeed(users_api))["data"]}

        def make(name):
            body = json.dumps({"username": name, "firstName": name, "displayName": name, "email": f"{name}@test.local"})
            return json.loads(machine.succeed(f"{users_api} -X POST -d '{body}'"))["id"]

        dana = users()["dana"]
        assert {"key": "managed-by", "value": "nix"} in [{k: c[k] for k in ("key", "value")} for c in dana["customClaims"]], dana
        # As Nix would have left a user it provisioned before the user was dropped from its config.
        gone = make("gone")
        machine.succeed(f"curl -fsS http://127.0.0.1:8094/api/custom-claims/user/{gone} -X PUT -H 'X-API-KEY: {key}' -H 'Content-Type: application/json' -d '[{{\"key\":\"managed-by\",\"value\":\"nix\"}}]'")
        make("guest")
        # A claim set in the UI, beside the marker: re-provisioning must keep it.
        machine.succeed(f"curl -fsS http://127.0.0.1:8094/api/custom-claims/user/{dana['id']} -X PUT -H 'X-API-KEY: {key}' -H 'Content-Type: application/json' -d '[{{\"key\":\"managed-by\",\"value\":\"nix\"}},{{\"key\":\"team\",\"value\":\"ops\"}}]'")

        machine.succeed("systemctl reset-failed pocket-id-provision-base.service && systemctl restart pocket-id-provision-base.service")
        machine.wait_for_unit("pocket-id-provision-base.service")

        after = users()
        assert after["gone"]["disabled"] is True, after["gone"]
        assert after["guest"]["disabled"] is False, after["guest"]
        assert after["dana"]["disabled"] is False, after["dana"]
        claims = {c["key"]: c["value"] for c in after["dana"]["customClaims"]}
        assert claims == {"managed-by": "nix", "team": "ops"}, after["dana"]

    def consumer_pid():
        return machine.succeed("systemctl show probe-consumer.service -p MainPID --value").strip()

    with subtest("rotation replaces the secret, keeps it and the previous one, and restarts the consumer"):
        secrets = f"curl -fsS http://127.0.0.1:8094/api/oidc/clients/{probe['id']}/secrets -H 'X-API-KEY: {key}'"
        before, pid = machine.succeed("cat /var/lib/homelab-oidc/probe/secret"), consumer_pid()
        # Back to back, past the start limit the base restart above already used. Three secrets made, one revoked.
        for _ in range(2):
            machine.succeed("systemctl reset-failed pocket-id-provision-client-probe.service && oidc-rotate probe")
        assert machine.succeed("cat /var/lib/homelab-oidc/probe/secret") != before
        machine.fail("test -e /var/lib/homelab-oidc/probe/rotate")
        assert len(json.loads(machine.succeed(secrets))) == 2
        assert consumer_pid() != pid, "the consumer was not restarted onto the new secret"

    def provision_invocation():
        return machine.succeed("systemctl show pocket-id-provision-client-probe.service -p InvocationID --value").strip()

    with subtest("a provider restart re-runs provisioning but leaves the apps running"):
        pid, invocation = consumer_pid(), provision_invocation()
        machine.succeed(
            "systemctl reset-failed pocket-id-provision-base.service pocket-id-provision-client-probe.service"
            " && systemctl restart pocket-id.service"
        )
        machine.wait_until_succeeds(f"test \"$(systemctl show pocket-id-provision-client-probe.service -p InvocationID --value)\" != {invocation}")
        machine.wait_for_unit("pocket-id-provision-client-probe.service")
        assert consumer_pid() == pid, "a provider restart restarted the consumer"

    with subtest("a lost secret is minted again without restarting the apps"):
        pid = consumer_pid()
        machine.succeed("rm /var/lib/homelab-oidc/probe/secret")
        machine.succeed("systemctl reset-failed pocket-id-provision-client-probe.service && systemctl restart pocket-id-provision-client-probe.service")
        machine.succeed("test -s /var/lib/homelab-oidc/probe/secret")
        assert consumer_pid() == pid, "re-provisioning restarted the consumer"

    with subtest("an app whose credentials are missing fails at start, not at the first login"):
        machine.succeed("mv /var/lib/homelab-oidc/probe/secret /tmp/probe-secret")
        machine.fail("systemctl restart probe-consumer.service")
        machine.succeed("systemctl show probe-consumer.service -p AssertResult --value | grep -qx no")
        machine.succeed("mv /tmp/probe-secret /var/lib/homelab-oidc/probe/secret && systemctl start probe-consumer.service")

    with subtest("a failed rotation leaves the secret in place and the consumer running"):
        current, pid = machine.succeed("cat /var/lib/homelab-oidc/probe/secret"), consumer_pid()
        machine.succeed(
            "systemctl reset-failed pocket-id-provision-client-probe.service"
            " && mkdir -p /run/systemd/system/pocket-id-provision-client-probe.service.d"
            " && printf '[Service]\\nExecStartPre=/run/current-system/sw/bin/false\\n' > /run/systemd/system/pocket-id-provision-client-probe.service.d/fail.conf"
            " && systemctl daemon-reload"
        )
        machine.fail("oidc-rotate probe")
        assert machine.succeed("cat /var/lib/homelab-oidc/probe/secret") == current
        machine.succeed("test -e /var/lib/homelab-oidc/probe/rotate")
        machine.succeed("systemctl is-active probe-consumer.service")
        assert consumer_pid() == pid, "a failed rotation restarted the consumer"
  '';
}
