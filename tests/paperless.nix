# Paperless: binds loopback, and a service account can change nothing and reads only documents shared with it.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-paperless";

  nodes.machine = {
    imports = [ common ];
    virtualisation.memorySize = 2048;
    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
    ];

    selfhost = {
      apps.paperless.enable = true;
      serviceAccounts.agent.services.paperless.enable = true;
    };
  };

  testScript =
    { nodes, ... }:
    let
      port = toString nodes.machine.selfhost.services.paperless.port;
      api = "http://127.0.0.1:${port}/api";
      secrets = nodes.machine.selfhost.runtimeSecretsDir;
      agentPassword = nodes.machine.selfhost.serviceAccounts.agent.services.paperless.passwordFile;
    in
    ''
      import json

      machine.wait_for_unit("paperless-configure.service")
      machine.fail("ss -tlnH 'sport = :${port}' | grep -vqE '127\\.0\\.0\\.1|::1'")

      admin = f"-u homelab-admin:{machine.succeed('cat ${secrets}/paperless-admin-password').strip()}"
      agent = f"-u agent:{machine.succeed('cat ${agentPassword}').strip()}"

      def get(auth, path):
          return json.loads(machine.succeed(f"curl -sS --fail-with-body {auth} '${api}{path}'"))

      def status(auth, path):
          return machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {auth} '${api}{path}'").strip()

      with subtest("the service account is read-only"):
          assert status(agent, "/documents/") == "200"
          machine.fail(
              f"curl -sS --fail-with-body {agent} -H 'Content-Type: application/json' -X POST '${api}/tags/' -d '{{\"name\":\"nope\"}}'"
          )

      with subtest("it reads a document once it is shared and nothing else"):
          machine.succeed("printf 'electricity bill' > /tmp/shared.txt; printf 'payslip' > /tmp/private.txt")
          for name in ["shared", "private"]:
              machine.succeed(f"curl -sS --fail-with-body {admin} -F document=@/tmp/{name}.txt -F title={name} '${api}/documents/post_document/'")
          machine.wait_until_succeeds(f"curl -sS --fail-with-body {admin} '${api}/documents/' | jq -e '.count == 2'", timeout=300)
          assert get(agent, "/documents/")["count"] == 0

          agent_id = get(admin, "/users/?username__iexact=agent")["results"][0]["id"]
          shared = get(admin, "/documents/?title__iexact=shared")["results"][0]["id"]
          machine.succeed(
              f"curl -sS --fail-with-body {admin} -H 'Content-Type: application/json' -X PATCH '${api}/documents/{shared}/' "
              f"-d '{{\"set_permissions\":{{\"view\":{{\"users\":[{agent_id}],\"groups\":[]}},\"change\":{{\"users\":[],\"groups\":[]}}}}}}'"
          )
          assert [d["title"] for d in get(agent, "/documents/")["results"]] == ["shared"]

          private = get(admin, "/documents/?title__iexact=private")["results"][0]["id"]
          for path in [f"/documents/{private}/", f"/documents/{private}/download/", f"/documents/{private}/notes/"]:
              assert status(agent, path) in ("403", "404"), path
          assert get(agent, "/search/?query=payslip")["documents"] == []

      with subtest("a login no longer declared is turned off, the declared one kept"):
          machine.succeed(
              f"curl -sS --fail-with-body {admin} -H 'Content-Type: application/json' -X POST '${api}/users/' "
              f"-d '{{\"username\":\"retired\",\"last_name\":\"selfhost service account\",\"password\":\"retired-account-password\",\"is_active\":true}}'"
          )
          machine.succeed("systemctl restart paperless-configure.service")
          assert get(admin, "/users/?username__iexact=retired")["results"][0]["is_active"] is False
          assert get(admin, "/users/?username__iexact=agent")["results"][0]["is_active"] is True
    '';
}
