# Nix is the source of truth for OIDC clients: undeclared clients and credential dirs go, declared ones stay.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-oidc-provision";

  nodes.machine = {
    imports = [ common ];
    selfhost = {
      users.dana = {
        email = "dana@test.local";
        firstName = "Dana";
        lastName = "Doe";
        groups = [ ];
      };
      mail = {
        host = "smtp.test.local";
        from = "admin@test.local";
        user = "admin@test.local";
        passwordFile = builtins.toFile "smtp-pw" "dummy";
      };
      auth.oidc.pocket-id.enable = true;
      # A registered service with no app behind it: enough to declare one OIDC client.
      services.probe = {
        port = 9001;
        access.model = "oidc";
        access.oidc.pkce = true;
        access.oidc.systemd.dependentServices = [ "probe-consumer" ];
      };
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

        machine.succeed("systemctl reset-failed pocket-id-provision-base.service && systemctl restart pocket-id-provision-base.service")
        machine.wait_for_unit("pocket-id-provision-base.service")

        after = users()
        assert after["gone"]["disabled"] is True, after["gone"]
        assert after["guest"]["disabled"] is False, after["guest"]
        assert after["dana"]["disabled"] is False, after["dana"]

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
