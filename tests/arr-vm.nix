# Radarr end to end through the shared arr builder: reaching `active` proves the reconcile, the queries confirm it, and UI changes survive it.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-arr";

  nodes.machine = {
    imports = [ common ];
    virtualisation.memorySize = 2048; # Radarr, Prowlarr and Transmission at once

    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
    ];

    # Radarr rejects a root folder whose path is absent, so arrange it (as the service user) first.
    systemd.tmpfiles.rules = [
      "d /mnt/media 0755 radarr radarr -"
      "d /mnt/media/movies 0755 radarr radarr -"
    ];

    # A real download client, linked by the framework: Radarr connection-tests it on save.
    selfhost.apps.transmission.enable = true;

    # ntfy is what makes the reconcile emit a notification connection; nothing is actually sent.
    selfhost.notify.ntfy.enable = true;
    selfhost.notify.topics.media.public = false;
    selfhost.services.radarr.integrations.notify.topic = "media";

    selfhost.monitoring.enable = true;

    # Links the local Radarr. No indexer definition works offline, so the declared one proves a clean skip.
    selfhost.apps.prowlarr = {
      enable = true;
      indexers = [
        {
          name = "Missing";
          definitionName = "no-such-definition";
        }
      ];
    };
    selfhost.services.prowlarr.integrations.notify.topic = "media";

    selfhost.apps.radarr = {
      enable = true;
      # Opting out of arrival notifications must not touch the failure ones.
      notifyOnImport = false;
      rootFolders = [ { path = "/mnt/media/movies"; } ];
      delayProfile.preferredProtocol = "torrent";
    };
  };

  testScript =
    { nodes, ... }:
    let
      port = toString nodes.machine.selfhost.services.radarr.port;
      api = "http://127.0.0.1:${port}/api/v3";
      exporterPort = toString nodes.machine.selfhost.apps.radarr.exporterPort;
      prowlarrApi = "http://127.0.0.1:${toString nodes.machine.selfhost.services.prowlarr.port}/api/v1";
    in
    ''
      import json
      import shlex

      machine.wait_for_unit("radarr.service")

      # Reaching active means every reconcile call (root folder, download client, delay profile) succeeded,
      # which also proves the generated API key and the *arr schema-fill path work end to end.
      machine.wait_for_unit("radarr-configure.service")

      key = machine.succeed("cat /var/lib/homelab-secrets/radarr-api-key").strip()

      # Count entries, not string occurrences.
      machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/rootfolder | jq -e --arg p /mnt/media/movies '.[] | select(.path==$p)' >/dev/null")
      machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/downloadclient | jq -e --arg n Transmission '.[] | select(.name==$n)' >/dev/null")
      machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/config/mediamanagement | jq -e '.autoUnmonitorPreviouslyDownloadedMovies == false' >/dev/null")

      # Health issues need a delivery; warnings stay off, as they are mostly "update available" and reach Prometheus anyway.
      machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/notification | jq -e '.[] | select(.name==\"ntfy\") | select(.onHealthIssue and .onHealthRestored and .onManualInteractionRequired and (.includeHealthWarnings == false))' >/dev/null")

      # Opting out of duplicate arrival messages must not opt out of the alerting.
      machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/notification | jq -e '.[] | select(.name==\"ntfy\") | select(.onDownload == false and .onUpgrade == false)' >/dev/null")

      # Drift correction: turn a flag off behind the reconcile's back and re-run.
      notification = json.loads(machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/notification | jq -c '.[] | select(.name==\"ntfy\")'"))
      notification["onHealthIssue"] = False
      # A field the framework does not set, as the UI would: it must survive the repair.
      for f in notification["fields"]:
          if f["name"] == "clickUrl":
              f["value"] = "https://radarr.test.local"
      machine.succeed(
          "curl -sf -X PUT -H 'X-Api-Key: {}' -H 'Content-Type: application/json' -d {} {}/notification/{}".format(
              key, shlex.quote(json.dumps(notification)), "${api}", notification["id"]
          )
      )

      mm = json.loads(machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/config/mediamanagement"))
      mm["autoUnmonitorPreviouslyDownloadedMovies"] = True
      machine.succeed(
          "curl -sf -X PUT -H 'X-Api-Key: {}' -H 'Content-Type: application/json' -d {} {}/config/mediamanagement".format(
              key, shlex.quote(json.dumps(mm)), "${api}"
          )
      )

      def clients():
          return {c["name"]: c for c in json.loads(machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/downloadclient"))}

      def put_client(c, method="PUT"):
          path = f"/downloadclient/{c['id']}" if method == "PUT" else "/downloadclient"
          machine.succeed(
              "curl -sf -X {} -H 'X-Api-Key: {}' -H 'Content-Type: application/json' -d {} {}{}".format(
                  method, key, shlex.quote(json.dumps(c)), "${api}", path
              )
          )

      linked = clients()["Transmission"]
      assert {f["name"]: f.get("value") for f in linked["fields"]}["movieCategory"] == "radarr", linked

      # What the UI sets: a priority on the linked client, and a second client of the same kind.
      linked["priority"] = 7
      put_client(linked)
      extra = {k: v for k, v in linked.items() if k != "id"} | {"name": "Extra", "priority": 1}
      put_client(extra, method="POST")

      # Idempotent: a second reconcile updates in place, still exactly one client, no duplicates or errors.
      machine.systemctl("restart radarr-configure.service")
      machine.wait_for_unit("radarr-configure.service")
      count = machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/downloadclient | jq --arg n Transmission '[.[] | select(.name==$n)] | length'").strip()
      assert count == "1", f"expected exactly one Transmission client after re-reconcile, got {count}"

      # ...and what the UI set survives: the reconcile owns only the declared fields of the declared client.
      after = clients()
      assert after["Transmission"]["priority"] == 7, after["Transmission"]
      assert after["Extra"]["enable"] is True, f"a client added in the UI was disabled: {after['Extra']}"

      # ...and the notification is repaired rather than skipped, still without duplicating.
      machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/notification | jq -e '.[] | select(.name==\"ntfy\") | select(.onHealthIssue)' >/dev/null")
      ntfy_count = machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/notification | jq '[.[] | select(.name==\"ntfy\")] | length'").strip()
      assert ntfy_count == "1", f"expected exactly one ntfy connection after re-reconcile, got {ntfy_count}"
      ntfy = json.loads(machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/notification | jq -c '.[] | select(.name==\"ntfy\")'"))
      assert {f["name"]: f.get("value") for f in ntfy["fields"]}["clickUrl"] == "https://radarr.test.local", ntfy["fields"]

      # ...and unmonitor-deleted is forced back off: a half-restored share must not unmonitor the library.
      machine.succeed(f"curl -sf -H 'X-Api-Key: {key}' ${api}/config/mediamanagement | jq -e '.autoUnmonitorPreviouslyDownloadedMovies == false' >/dev/null")

      with subtest("prowlarr links radarr, keeps one entry per run, and skips an indexer it cannot create"):
          machine.wait_for_unit("prowlarr-configure.service")
          pkey = machine.succeed("cat /var/lib/homelab-secrets/prowlarr-api-key").strip()

          def prowlarr(path):
              return json.loads(machine.succeed(f"curl -sf -H 'X-Api-Key: {pkey}' ${prowlarrApi}/{path}"))

          linked = [a for a in prowlarr("applications") if a["name"] == "Radarr"]
          assert len(linked) == 1, linked
          fields = {f["name"]: f.get("value") for f in linked[0]["fields"]}
          assert fields["baseUrl"] == "${nodes.machine.selfhost.services.radarr.url}" and linked[0]["syncLevel"] == "fullSync", linked
          assert [n["name"] for n in prowlarr("notification")] == ["ntfy"]
          machine.succeed("journalctl -u prowlarr-configure.service | grep -q 'No indexer definition no-such-definition'")

          machine.succeed("systemctl restart prowlarr-configure.service")
          assert len([a for a in prowlarr("applications") if a["name"] == "Radarr"]) == 1
          assert len(prowlarr("notification")) == 1

      # The backup hook fetches the library list with the generated key.
      machine.succeed("mkdir -p /tmp/radarr-backup && OUTPUT_DIR=/tmp/radarr-backup ${pkgs.lib.getExe nodes.machine.selfhost.services.radarr.backup.package}")
      machine.succeed("jq -e 'type == \"array\"' /tmp/radarr-backup/movies.json")

      # exportarr must actually authenticate against Radarr, not merely listen: system_health_issues only
      # appears once the health collector has talked to the API with the generated key.
      machine.wait_for_unit("prometheus-exportarr-radarr-exporter.service")
      machine.wait_for_open_port(${exporterPort})
      machine.wait_until_succeeds("curl -sf http://127.0.0.1:${exporterPort}/metrics | grep '^radarr_system_health_issues' >/dev/null", timeout=60)

      # exportarr degrades rather than failing the scrape, so a broken collector shows up only here.
      metrics = machine.succeed("curl -sf http://127.0.0.1:${exporterPort}/metrics")
      errored = [
          line
          for line in metrics.splitlines()
          if "collector_error" in line and not line.startswith("#") and not line.endswith(" 0")
      ]
      assert not errored, f"exportarr collectors reporting errors: {errored}"
    '';
}
