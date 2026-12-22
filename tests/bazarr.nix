# Bazarr end to end: settings pinned at start, profiles reconciled without deleting the UI's; `active` proves it, the queries confirm it.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-bazarr";

  nodes.machine = {
    imports = [ common ];

    environment.systemPackages = [
      pkgs.curl
      pkgs.jq
      pkgs.sqlite
    ];

    systemd.tmpfiles.rules = [
      "d /mnt/media 0755 sonarr sonarr -"
      "d /mnt/media/tv 0755 sonarr sonarr -"
    ];

    selfhost.monitoring.enable = true;

    selfhost.apps.sonarr = {
      enable = true;
      rootFolders = [ { path = "/mnt/media/tv"; } ];
    };

    selfhost.apps.bazarr = {
      enable = true; # the local Sonarr links itself
      languageProfiles = [
        {
          name = "English";
          languages = [ "en" ];
          cutoff = "en";
        }
        {
          name = "Multi";
          languages = [
            "en"
            "fr"
          ];
        }
      ];
      defaultProfile = "English";
    };

    # Stands in for provider config: a plain freeform setting the framework knows nothing about.
    services.bazarr.settings.general.minimum_score = 92;
  };

  testScript =
    { nodes, ... }:
    let
      port = toString nodes.machine.selfhost.services.bazarr.port;
      api = "http://127.0.0.1:${port}/api";
      exporterPort = toString nodes.machine.selfhost.apps.bazarr.exporterPort;
      backup = pkgs.lib.getExe nodes.machine.selfhost.services.bazarr.backup.package;
    in
    ''
      import json

      machine.wait_for_unit("bazarr.service")
      machine.wait_for_open_port(${port})

      # The pinned key is what makes the rest possible: without it the reconcile cannot authenticate.
      key = machine.succeed("cat /var/lib/homelab-secrets/bazarr-api-key").strip()
      machine.succeed(f"curl -sf -H 'X-API-KEY: {key}' ${api}/system/status >/dev/null")

      machine.wait_for_unit("bazarr-configure.service")

      # Profiles live in the database, not config.yaml, and with no profile Bazarr fetches nothing.
      profiles = json.loads(machine.succeed(f"curl -sf -H 'X-API-KEY: {key}' ${api}/system/languages/profiles"))
      by_name = {p["name"]: p for p in profiles}
      assert set(by_name) == {"English", "Multi"}, f"unexpected profiles: {list(by_name)}"
      assert [i["language"] for i in by_name["English"]["items"]] == ["en"]
      assert [i["language"] for i in by_name["Multi"]["items"]] == ["en", "fr"]

      # cutoff refers to an item id, so a wrong mapping silently changes when Bazarr stops searching.
      english = by_name["English"]
      assert english["cutoff"] == english["items"][0]["id"], f"cutoff not mapped to the item id: {english}"
      assert by_name["Multi"]["cutoff"] is None, "profile without a cutoff should keep searching"

      # ...and the other half: settings that live in config.yaml, including the freeform passthrough.
      settings = json.loads(machine.succeed(f"curl -sf -H 'X-API-KEY: {key}' ${api}/system/settings"))
      assert settings["general"]["ip"] == "127.0.0.1", "not bound to localhost"
      assert settings["auth"]["type"] is None, "login page enabled behind forward-auth"
      assert settings["general"]["use_sonarr"] is True, "sonarr link not enabled"
      assert settings["sonarr"]["port"] == ${toString nodes.machine.selfhost.services.sonarr.port}
      assert settings["general"]["minimum_score"] == 92, "freeform setting not applied"
      assert settings["general"]["serie_default_enabled"] is True, "default profile not enabled"
      assert settings["general"]["serie_default_profile"] == english["profileId"]

      # Sonarr's key must have been read from disk at start, never baked into the store.
      sonarr_key = machine.succeed("cat /var/lib/homelab-secrets/sonarr-api-key").strip()
      assert settings["sonarr"]["apikey"] == sonarr_key, "sonarr api key not wired through"

      # Idempotent: re-running must not duplicate profiles or renumber them (media points at profileId).
      machine.systemctl("restart bazarr-configure.service")
      machine.wait_for_unit("bazarr-configure.service")
      again = json.loads(machine.succeed(f"curl -sf -H 'X-API-KEY: {key}' ${api}/system/languages/profiles"))
      assert len(again) == 2, f"expected 2 profiles after re-reconcile, got {len(again)}"
      assert {p["name"]: p["profileId"] for p in again} == {p["name"]: p["profileId"] for p in profiles}, \
          "profile ids changed on re-reconcile"

      # What the UI does: a profile of its own, and a flag on a declared language.
      ui = json.loads(machine.succeed(f"curl -sf -H 'X-API-KEY: {key}' ${api}/system/languages/profiles"))
      for p in ui:
          if p["name"] == "Multi":
              p["items"][1]["forced"] = "True"
      ui.append({"profileId": 99, "name": "Japanese", "cutoff": None, "mustContain": [], "mustNotContain": [], "originalFormat": False, "tag": None,
                 "items": [{"id": 1, "language": "ja", "audio_exclude": "False", "audio_only_include": "False", "forced": "False", "hi": "False"}]})
      machine.succeed(f"curl -sf -X POST -H 'X-API-KEY: {key}' --data-urlencode 'languages-profiles={json.dumps(ui)}' ${api}/system/settings")

      # Dropping the first profile from Nix and adding one: the new one must not take an id another holds.
      machine.succeed(
          "mkdir -p /run/systemd/system/bazarr-configure.service.d"
          " && jq '.languageProfiles = [{name: \"Multi\", languages: [\"en\", \"fr\"]}, {name: \"New\", languages: [\"de\"]}]"
          " | .defaultProfile = \"Multi\"' \"$(systemctl show bazarr-configure -p Environment --value | tr ' ' '\\n' | sed -n 's/^BAZARR_CONFIG_FILE=//p')\" > /run/bazarr-changed.json"
          " && printf '[Service]\\nEnvironment=BAZARR_CONFIG_FILE=/run/bazarr-changed.json\\n' > /run/systemd/system/bazarr-configure.service.d/changed.conf"
          " && systemctl daemon-reload && systemctl restart bazarr-configure.service"
      )
      after = {p["name"]: p for p in json.loads(machine.succeed(f"curl -sf -H 'X-API-KEY: {key}' ${api}/system/languages/profiles"))}
      changed = {name: p["profileId"] for name, p in after.items()}
      # Nothing the UI made, or Nix stopped declaring, is deleted.
      assert set(changed) == {"English", "Multi", "New", "Japanese"}, f"unexpected profiles: {changed}"
      assert changed["Multi"] == by_name["Multi"]["profileId"], "the kept profile was renumbered"
      assert len(set(changed.values())) == 4, f"two profiles share an id: {changed}"
      assert after["Multi"]["items"][1]["forced"] == "True", f"a flag set in the UI was reset: {after['Multi']}"

      machine.wait_for_unit("prometheus-exportarr-bazarr-exporter.service")
      machine.wait_until_succeeds("curl -sf http://127.0.0.1:${exporterPort}/metrics | grep '^bazarr_' >/dev/null", timeout=60)

      # A consistent copy of the live database, not a cp that can catch a half-written page.
      machine.succeed("mkdir /tmp/out && OUTPUT_DIR=/tmp/out ${backup}")
      machine.succeed("sqlite3 /tmp/out/bazarr.db 'PRAGMA integrity_check' | grep -qx ok")
    '';
}
