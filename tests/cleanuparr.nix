# Cleanuparr end-to-end: the native service takes over an existing state directory, then the reconcile
# bootstraps the provisioning account and links the local Sonarr and Transmission. cleanuparr-configure errors
# on any failed call, so reaching `active` proves it; the queries confirm what landed in the database.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-cleanuparr";

  nodes.machine = {
    imports = [ common ];

    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
    ];

    # Stands in for state a previous deployment left, owned by a user that no longer exists.
    systemd.tmpfiles.rules = [
      "d /mnt/media 0755 sonarr sonarr -"
      "d /mnt/media/tv 0755 sonarr sonarr -"
      "d /var/lib/cleanuparr 0750 49031 49031 -"
      "f /var/lib/cleanuparr/marker 0640 49031 49031 - previous"
    ];

    selfhost.apps.sonarr = {
      enable = true;
      rootFolders = [ { path = "/mnt/media/tv"; } ];
    };
    selfhost.apps.transmission.enable = true;

    selfhost.apps.cleanuparr = {
      enable = true;
      failedImportMaxStrikes = 5;
      stallRule = {
        name = "Stalled";
        enabled = true;
        maxStrikes = 5;
        privacyType = "Public";
        minCompletionPercentage = 0;
        maxCompletionPercentage = 100;
        resetStrikesOnProgress = true;
        deletePrivateTorrentsFromClient = false;
        changeCategory = false;
      };
    };
  };

  testScript =
    { nodes, ... }:
    let
      port = toString nodes.machine.selfhost.services.cleanuparr.port;
      api = "http://127.0.0.1:${port}/api";
    in
    ''
      import json

      machine.wait_for_unit("cleanuparr.service")
      machine.wait_for_open_port(${port})
      machine.wait_for_unit("cleanuparr-configure.service")

      # The previous state moved under the dynamic user, ownership and all.
      machine.succeed("test -L /var/lib/cleanuparr")
      machine.succeed("grep -q previous /var/lib/private/cleanuparr/marker")
      machine.succeed("test -s /var/lib/private/cleanuparr/cleanuparr.db")
      pid = machine.succeed("systemctl show -P MainPID cleanuparr").strip()
      service_uid = machine.succeed(f"stat -c %u /proc/{pid}").strip()
      owners = set(machine.succeed("stat -c %u /var/lib/private/cleanuparr/* /var/lib/private/cleanuparr").split())
      assert owners == {service_uid}, f"state owned by {owners}, service runs as {service_uid}"

      password = machine.succeed("cat /var/lib/homelab-secrets/cleanuparr-provisioner-password").strip()
      login = json.dumps({"username": "provisioner", "password": password})
      token = json.loads(machine.succeed(
          f"curl -sf -H 'Content-Type: application/json' -d '{login}' ${api}/auth/login"
      ))["tokens"]["accessToken"]

      def get(path):
          return json.loads(machine.succeed(f"curl -sf -H 'Authorization: Bearer {token}' ${api}/{path}"))

      def snapshot():
          return {
              "sonarr": [i["name"] for i in get("configuration/sonarr")["instances"]],
              "clients": [c["name"] for c in get("configuration/download_client")["clients"]],
              "stall": [r["name"] for r in get("queue-rules/stall")],
          }

      before = snapshot()
      assert before == {"sonarr": ["Sonarr"], "clients": ["Transmission"], "stall": ["Stalled"]}, before

      sonarr = get("configuration/sonarr")
      assert sonarr["failedImportMaxStrikes"] == 5, sonarr
      assert sonarr["instances"][0]["url"].rstrip("/") == "${nodes.machine.selfhost.services.sonarr.url}", sonarr

      queue = get("configuration/queue_cleaner")
      assert queue["enabled"] is True, queue
      assert queue["failedImport"]["maxStrikes"] == 5, queue

      # Idempotent: a second run updates in place and creates nothing.
      machine.systemctl("restart cleanuparr-configure.service")
      machine.wait_for_unit("cleanuparr-configure.service")
      assert snapshot() == before, "re-reconcile duplicated entries"
    '';
}
