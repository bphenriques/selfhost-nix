# Kavita: the admin it signs in as, a library created then moved, Kavita's own settings kept, per-user age and libraries.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-kavita";

  nodes.machine =
    { config, ... }:
    {
      imports = [ common ];
      virtualisation.memorySize = 2048;
      environment.systemPackages = [
        pkgs.jq
        pkgs.sqlite
      ];

      selfhost.apps.kavita = {
        enable = true;
        libraries = [
          {
            name = "Books";
            type = "Book";
            folders = [ "/srv/books" ];
            fileTypes = [
              "Epub"
              "Pdf"
            ];
          }
        ];
      };

      systemd.tmpfiles.rules = [
        "d /srv/books 0755 ${config.services.kavita.user} ${config.services.kavita.user} -"
        "d /srv/library 0755 ${config.services.kavita.user} ${config.services.kavita.user} -"
      ];
    };

  testScript =
    { nodes, ... }:
    let
      port = toString nodes.machine.selfhost.services.kavita.port;
      api = "http://127.0.0.1:${port}/api";
      backup = pkgs.lib.getExe nodes.machine.selfhost.services.kavita.backup.package;
    in
    ''
      import json

      machine.wait_for_unit("kavita-configure.service")
      machine.fail("ss -tlnH 'sport = :${port}' | grep -vqE '127\\.0\\.0\\.1|::1'")

      password = machine.succeed("cat /var/lib/homelab-secrets/kavita-admin-password").strip()
      token = json.loads(machine.succeed(
          f"curl -sf -X POST ${api}/Account/login -H 'Content-Type: application/json' "
          f"-d '{{\"username\":\"admin\",\"password\":\"{password}\"}}'"
      ))["token"]
      auth = f"-H 'Authorization: Bearer {token}'"

      def api(path, method="GET", body=None):
          data = f"-X {method} -H 'Content-Type: application/json' -d '{json.dumps(body)}'" if body is not None else ""
          return json.loads(machine.succeed(f"curl -sf {auth} {data} '${api}{path}'") or "null")

      def books():
          return next(l for l in api("/Library/libraries") if l["name"] == "Books")

      with subtest("the declared library exists as declared"):
          lib = books()
          assert lib["type"] == 2 and lib["folders"] == ["/srv/books"], lib
          assert sorted(lib["libraryFileTypes"]) == [2, 3], lib
          assert api("/Settings")["allowStatCollection"] is False

      with subtest("a setting made in Kavita survives, and a second run changes nothing"):
          lib = books()
          lib["includeInDashboard"] = False
          lib["fileGroupTypes"] = lib["libraryFileTypes"]  # the listing names it differently from the update
          api("/Library/update", "POST", lib)
          machine.succeed("systemctl restart kavita-configure.service")
          machine.succeed("journalctl -u kavita-configure.service | grep -q 'Library Books up to date'")
          assert books()["includeInDashboard"] is False

      with subtest("moving the folder in config moves the library"):
          machine.succeed(
              "mkdir -p /run/systemd/system/kavita-configure.service.d"
              " && jq '.libraries[0].folders = [\"/srv/library\"]'"
              " \"$(systemctl show kavita-configure -p Environment --value | tr ' ' '\\n' | sed -n 's/^KAVITA_CONFIG_FILE=//p')\""
              " > /run/kavita-moved.json"
              " && printf '[Service]\\nEnvironment=KAVITA_CONFIG_FILE=/run/kavita-moved.json\\n'"
              " > /run/systemd/system/kavita-configure.service.d/moved.conf"
              " && systemctl daemon-reload && systemctl restart kavita-configure.service"
          )
          assert books()["folders"] == ["/srv/library"], books()

      # Stands in for a first OIDC sign-in, which a VM cannot do: an invited account marked confirmed and OIDC in the database.
      with subtest("an OIDC account gets its user's age rating and libraries, and keeps them"):
          api("/Account/invite", "POST", {"email": "kid@test.local", "roles": ["Login"], "libraries": [], "ageRestriction": {"ageRating": -1, "includeUnknowns": True}})
          machine.succeed(
              "sqlite3 /var/lib/kavita/config/kavita.db"
              " \"UPDATE AspNetUsers SET IdentityProvider = 1, EmailConfirmed = 1, UserName = 'kid', NormalizedUserName = 'KID' WHERE Email = 'kid@test.local'\""
          )
          oidc = {
              "providerName": "Login with SSO", "defaultRoles": ["Login", "Download"], "identityProvider": 1, "admins": [],
              # What default.nix derives from one Teen-limited user scoped to Books: new accounts fail closed.
              "newAccount": {"ageRating": 8, "includeUnrated": False, "libraries": []},
              "users": {"kid": {"ageRating": 8, "includeUnrated": False, "libraries": ["Books"]}},
          }
          machine.succeed(
              f"jq --argjson oidc '{json.dumps(oidc)}' '.oidc = $oidc' /run/kavita-moved.json > /run/kavita-oidc.json"
              " && sed -i 's|kavita-moved.json|kavita-oidc.json|' /run/systemd/system/kavita-configure.service.d/moved.conf"
              " && systemctl daemon-reload && systemctl reset-failed kavita-configure.service"
              " && systemctl restart kavita-configure.service"
          )
          defaults = api("/Settings")["oidcConfig"]
          assert defaults["defaultAgeRestriction"] == 8 and defaults["defaultLibraries"] == [], defaults
          assert defaults["defaultIncludeUnknowns"] is False, defaults
          kid = next(u for u in api("/Users") if u["username"] == "kid")
          assert kid["ageRestriction"] == {"ageRating": 8, "includeUnknowns": False}, kid
          assert [l["name"] for l in kid["libraries"]] == ["Books"], kid
          assert sorted(r for r in kid["roles"] if r != "Pleb") == ["Download", "Login"], kid
          machine.succeed("systemctl restart kavita-configure.service")
          machine.succeed("journalctl -u kavita-configure.service | grep -q 'kid up to date'")

      with subtest("the backup hook copies the database"):
          machine.succeed("mkdir /tmp/out && OUTPUT_DIR=/tmp/out ${backup}")
          machine.succeed("sqlite3 /tmp/out/kavita.db 'SELECT count(*) FROM AspNetUsers'")
    '';
}
