# Properties between entries (unique hosts and ports, folded inventories), so every app is on; one app is apps.nix.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  stub = "/run/secrets/stub";

  # A function module, so `backup.package` resolves against the overlaid pkgs inside the config.
  cfg = evalConfig (
    { config, pkgs, ... }:
    {
      networking.nftables.enable = true; # WireGuard's access table
      networking.useNetworkd = true; # WireGuard's peers are a networkd drop-in
      networking.useHostResolvConf = false; # the eval base is a container, which networkd's resolved refuses
      selfhost = {
        ingress = {
          traefik.enable = true;
          acme = {
            email = "admin@test.local";
            dns01.provider = "cloudflare";
            dns01.credentialsEnvFile = stub;
          };
        };

        auth = {
          oidc.pocket-id.enable = true;
          oidc.rotation.enable = true;
          forwardAuth.tinyauth.enable = true;
        };

        notify.ntfy.enable = true;
        # Nothing self-registers a topic, so the provider has exactly the names declared here, and
        # Alertmanager throws until one is pointed at it.
        notify.topics.ops.public = false;
        services.alertmanager.integrations.notify.topic = "ops";
        # Presentation is the consumer's: what a framework entry shows must take an override.
        services.prometheus.displayName = "Metrics";
        services.alertmanager.meta.description = "Alerts";
        auth.oidc.provider.displayName = "SSO";

        monitoring = {
          enable = true;
          alertmanager.enable = true;
        };

        storage.mounts.smb = {
          enable = true;
          hostname = "192.168.1.10";
          credentialsFile = stub;
          shares.media.gid = 5001;
        };

        backup = {
          targets.local = {
            repository = "/var/lib/homelab-backup";
            passwordFile = stub;
            retention = {
              daily = "7 days";
              weekly = "1 month";
              monthly = "1 year";
              yearly = "2 years";
            };
            # Derived, so a newly added backup hook is covered here instead of going stale.
            services = lib.attrNames (lib.filterAttrs (_: s: s.backup.package != null) config.selfhost.services);
          };
        };

        apps = {
          bazarr = {
            enable = true;
            apiKeyFile = stub;
          };
          bentopdf.enable = true;
          cleanuparr.enable = true;
          coturn = {
            enable = true;
            advertisedAddresses = [ "192.168.1.10" ];
          };
          couchdb.enable = true;
          desec = {
            enable = true;
            tokenFile = stub;
            domains = [ "test.local" ];
          };
          filebrowser-quantum.enable = true;
          gitea.enable = true;
          homepage.enable = true;
          immich.enable = true;
          jellyfin.enable = true;
          kavita.enable = true;
          miniflux.enable = true;
          open-webui.enable = true;
          paperless.enable = true;
          prowlarr.enable = true;
          radarr.enable = true;
          radicale.enable = true;
          romm.enable = true;
          seerr = {
            enable = true;
            radarr = {
              rootFolder = "/srv/movies";
              qualityProfile = "Any";
            };
            sonarr = {
              rootFolder = "/srv/tv";
              qualityProfile = "Any";
            };
          };
          sonarr.enable = true;
          transmission.enable = true;
          wireguard = {
            enable = true;
            address = "10.100.0.1/24";
            clientSubnet = "10.100.0.0/24";
            endpoint = "vpn.test.local";
            dns = "1.1.1.1";
          };
        };

        users.admin.services = {
          filebrowser-quantum = {
            enable = true;
            storage.media = "rw";
          };
          gitea.enable = true;
          immich.enable = true;
          jellyfin.enable = true;
          radicale.enable = true;
        };
      };
    }
  );

  failed = lib.filter (a: !a.assertion) cfg.assertions;
in
# The uniqueness assertions (public hosts, listening ports) only have anything to compare with the whole
# set enabled, and are the reason this check exists at all.
assert lib.assertMsg (failed == [ ]) "assertions fired: ${lib.concatMapStringsSep "; " (a: a.message) failed}";
assert lib.assertMsg (cfg.system.build.toplevel.drvPath != null) "the full surface must evaluate";
# Read only by consumers, and it folds every registry entry into one value, so nothing per-app forces it.
assert lib.assertMsg (builtins.deepSeq cfg.selfhost.dashboards.generatedTiles true) "tiles must evaluate";
pkgs.runCommand "selfhost-cross-service-eval" { } "touch $out"
