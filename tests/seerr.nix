# Seerr: the wizard finishes unattended through Jellyfin, Radarr is linked with its profile, ntfy is set, a Jellyfin user is
# imported with exactly the managed permissions, and a rerun is idempotent.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-seerr";

  nodes.machine =
    { config, ... }:
    {
      imports = [ common ];
      virtualisation.memorySize = 4096;
      # Jellyfin refuses to start with under 2 GiB free in its data directory.
      virtualisation.diskSize = 8192;
      environment.systemPackages = [
        pkgs.jq
        pkgs.sqlite
      ];

      systemd.tmpfiles.rules = [ "d /srv/movies 0755 radarr radarr -" ];

      selfhost = {
        notify.ntfy.enable = true;
        notify.topics.media.public = false;
        services.seerr.integrations.notify.topic = "media";
        apps.jellyfin.enable = true;
        apps.radarr = {
          enable = true;
          rootFolders = [ { path = "/srv/movies"; } ];
        };
        apps.seerr = {
          enable = true;
          radarr = {
            rootFolder = "/srv/movies";
            qualityProfile = "Any";
          };
        };

        users.carol = {
          email = "carol@test.local";
          firstName = "Carol";
          lastName = "User";
          auth.oidc.enable = false;
          services.jellyfin = {
            enable = true;
            passwordFile = "/etc/carol-jellyfin-password";
          };
          services.seerr = {
            enable = true;
            permissions.autoApprove = true;
          };
        };
      };

      environment.etc."carol-jellyfin-password" = {
        text = "carol-local-password";
        mode = "0400";
      };
    };

  testScript =
    { nodes, ... }:
    let
      port = toString nodes.machine.selfhost.services.seerr.port;
      api = "http://127.0.0.1:${port}/api/v1";
      radarrPort = toString nodes.machine.selfhost.services.radarr.port;
      backup = nodes.machine.selfhost.services.seerr.backup.package;
    in
    ''
      import json

      machine.wait_for_unit("seerr-configure.service", timeout=600)
      machine.fail("ss -tlnH 'sport = :${port}' | grep -vqE '127\\.0\\.0\\.1|::1'")

      key = machine.succeed("cat /var/lib/homelab-secrets/seerr-api-key").strip()

      def api(path):
          return json.loads(machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' '${api}{path}'"))

      with subtest("the wizard finished unattended, with the API key from the environment"):
          assert api("/settings/public")["initialized"] is True
          assert api("/settings/main")["apiKey"] == key

      with subtest("Radarr is linked with the profile resolved by name"):
          radarr_key = machine.succeed("cat /var/lib/homelab-secrets/radarr-api-key").strip()
          profiles = json.loads(machine.succeed(
              f"curl -sf -H 'X-Api-Key: {radarr_key}' http://127.0.0.1:${radarrPort}/api/v3/qualityprofile"
          ))
          any_id = next(p["id"] for p in profiles if p["name"] == "Any")
          [server] = api("/settings/radarr")
          assert server["activeProfileId"] == any_id and server["activeDirectory"] == "/srv/movies", server
          assert server["minimumAvailability"] == "released", server

      with subtest("carol is imported with exactly the managed permissions"):
          carol = next(u for u in api("/user?take=100")["results"] if u.get("jellyfinUsername") == "carol")
          perms = carol["permissions"]
          assert perms & 32 and perms & 128, perms  # request, auto-approve
          assert not perms & 8192 and not perms & 67108864, perms  # no advanced requests, no recently added

      with subtest("ntfy carries approved, available and failed requests, with the token from its credential"):
          ntfy = api("/settings/notifications/ntfy")
          assert ntfy["enabled"] and ntfy["types"] == 28 and ntfy["options"]["topic"] == "media", ntfy
          assert ntfy["options"]["token"], ntfy

      with subtest("a rerun changes nothing it owns, and keeps what the UI set on the Radarr server"):
          [server] = api("/settings/radarr")
          edited = {k: v for k, v in server.items() if k != "id"} | {"syncEnabled": True, "preventSearch": True}
          machine.succeed(
              f"curl -sf -X PUT -H 'X-Api-Key: {key}' -H 'Content-Type: application/json'"
              f" -d '{json.dumps(edited)}' '${api}/settings/radarr/{server['id']}'"
          )
          # Event types are seeded once, then the UI's: pick only "available".
          ntfy = api("/settings/notifications/ntfy") | {"types": 8}
          machine.succeed(
              f"curl -sf -X POST -H 'X-Api-Key: {key}' -H 'Content-Type: application/json'"
              f" -d '{json.dumps(ntfy)}' '${api}/settings/notifications/ntfy'"
          )
          machine.succeed("systemctl restart seerr-configure.service")
          machine.succeed("journalctl -u seerr-configure.service | grep -q 'Seerr already initialized'")
          machine.succeed("journalctl -u seerr-configure.service | grep -q 'carol permissions up to date'")
          assert len(api("/settings/radarr")) == 1
          [server] = api("/settings/radarr")
          assert server["syncEnabled"] is True and server["preventSearch"] is True, server
          ntfy = api("/settings/notifications/ntfy")
          assert ntfy["types"] == 8 and ntfy["enabled"] and ntfy["options"]["topic"] == "media", ntfy

      with subtest("the backup hook copies the database and settings"):
          machine.succeed("mkdir /tmp/out && OUTPUT_DIR=/tmp/out ${pkgs.lib.getExe backup}")
          machine.succeed("sqlite3 /tmp/out/db.sqlite3 'SELECT count(*) FROM user' && test -s /tmp/out/settings.json")
    '';
}
