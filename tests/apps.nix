# One eval check per app, enabled alone with no auth provider (the worst case), so a broken app names itself.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  stub = "/run/secrets/stub";

  # Extra config an app needs before it can evaluate at all (paths it must be told, not defaults).
  apps = {
    bazarr.apiKeyFile = stub;
    bentopdf = { };
    cleanuparr = { };
    coturn = { };
    couchdb = { };
    desec = {
      tokenFile = stub;
      domains = [ "test.local" ];
    };
    filebrowser-quantum = { };
    gitea = { };
    homepage = { };
    immich = { };
    jellyfin = { };
    kavita = { };
    miniflux = { };
    open-webui = { };
    paperless = { };
    prowlarr = { };
    radarr = { };
    radicale = { };
    romm = { };
    seerr = { };
    sonarr = { };
    transmission = { };
    wireguard = {
      address = "10.100.0.1/24";
      clientSubnet = "10.100.0.0/24";
      endpoint = "vpn.test.local";
      dns = "1.1.1.1";
    };
  };

  # Host config an app asserts but leaves to the host.
  hostConfig = {
    wireguard.networking = {
      nftables.enable = true;
      useNetworkd = true;
      useHostResolvConf = false; # the eval base is a container, which networkd's resolved refuses
    };
    seerr.selfhost.apps.jellyfin.enable = true;
  };

  mkAppCheck =
    name: extra:
    let
      cfg = evalConfig {
        imports = [
          {
            selfhost.apps.${name} = {
              enable = true;
            }
            // extra;
          }
          (hostConfig.${name} or { })
        ];
      };
      failed = lib.filter (a: !a.assertion) cfg.assertions;
      # Not every app registers under its own name (none currently differ, but don't assume).
      entry = cfg.selfhost.services.${name} or null;
    in
    assert lib.assertMsg (failed == [ ]) "apps.${name} alone: ${lib.concatMapStringsSep "; " (a: a.message) failed}";
    assert lib.assertMsg (cfg.system.build.toplevel.drvPath != null) "apps.${name} alone must evaluate";
    # The property the whole access model exists to guarantee: nothing that authenticates nobody goes up
    # on a host with no gateway to authenticate for it.
    assert lib.assertMsg (
      entry == null || entry.access.model != "forwardAuth" || !entry.ingress.enable
    ) "apps.${name} declares access.model = \"forwardAuth\" but is routed with no provider active";
    pkgs.runCommand "selfhost-app-${name}-eval" { } "touch $out";
in
lib.mapAttrs' (name: extra: lib.nameValuePair "app-${name}-eval" (mkAppCheck name extra)) apps
