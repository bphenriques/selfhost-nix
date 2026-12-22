# RomM app. Upstream's nginx vhost serves the frontend, downloads and emulator headers, so ingress routes to it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.romm;
  serviceCfg = cfg.services.romm;
  oidcCfg = cfg.auth.oidc;
  rommCfg = config.services.romm;

  federated = serviceCfg.access.model == "oidc";
  publicIsTls = lib.hasPrefix "https://" serviceCfg.publicUrl;

  units = [
    "romm"
    "romm-worker"
    "romm-scheduler"
  ]
  ++ lib.optional rommCfg.watcher.enable "romm-watcher";

  yamlFormat = pkgs.formats.yaml { };
  rendered = lib.generators.toYAML { } app.settings;
  configFile = pkgs.writeText "romm-config.yml" rendered;

  declarative = app.settings != { };

  # Drop once nixpkgs' romm (5.4.1 still wraps rqscheduler) uses `rq cron`, runs the `scans` queue with --with-scheduler and ships croniter.
  package = pkgs.romm.overrideAttrs (
    finalAttrs: prevAttrs: {
      passthru = prevAttrs.passthru // {
        pythonEnv = prevAttrs.passthru.pythonEnv.override (old: {
          extraLibs = old.extraLibs ++ [ old.python.pkgs.croniter ];
        });
      };

      postInstall =
        let
          inherit (finalAttrs.passthru) pythonEnv;
          backend = "$out/share/romm/backend";
        in
        (prevAttrs.postInstall or "")
        + ''
          rm $out/bin/romm-scheduler $out/bin/romm-worker

          makeWrapper ${pythonEnv}/bin/rq $out/bin/romm-scheduler \
            --chdir ${backend} \
            --set PYTHONPATH ${backend} \
            --prefix PATH : ${lib.makeBinPath [ pkgs.p7zip ]} \
            --add-flags "cron --path ${backend} --connection-class handler.redis_handler.RomMRedis tasks.cron_config"

          # `scans` goes last on the one worker, so a long scan never jumps the short jobs; --with-scheduler releases delayed ones.
          makeWrapper ${pythonEnv}/bin/rq $out/bin/romm-worker \
            --chdir ${backend} \
            --set PYTHONPATH ${backend} \
            --prefix PATH : ${lib.makeBinPath [ pkgs.p7zip ]} \
            --add-flags "worker --path ${backend} --worker-class handler.rq_worker.RomMWorker --connection-class handler.redis_handler.RomMRedis --with-scheduler high default low scans"
        '';
    }
  );
  # A config carrying a generated password cannot sit in the world-readable store, so it renders at boot.
  secretBearing = lib.any (placeholder: lib.hasInfix placeholder rendered) (lib.attrValues cfg.runtimePlaceholder);
  configPath = if secretBearing then cfg.runtimeTemplates."romm-config.yml".path else "${configFile}";

  turn = cfg.apps.coturn;
  turnLogin = "romm";
in
{
  options.selfhost.apps.romm = {
    enable = lib.mkEnableOption "the first-party RomM app (ROM library manager)";

    settings = lib.mkOption {
      inherit (yamlFormat) type;
      default = { };
      example = {
        system.platforms.megadrive = "genesis";
        exclude.roms.multi_file.names = [ "artwork" ];
      };
      description = "RomM's `config.yml`: platform bindings, scan exclusions, EmulatorJS. Linked in rather than written, so RomM reports it read-only and its own config editor refuses to save. Empty leaves the file to RomM. Keys are upstream's, see <https://github.com/rommapp/romm/blob/master/examples/config.example.yml>.";
    };

    netplay.enable = lib.mkOption {
      type = lib.types.bool;
      default = turn.enable;
      defaultText = lib.literalExpression "config.selfhost.apps.coturn.enable";
      description = "Point EmulatorJS netplay at the coturn app, with a generated TURN credential and a STUN/TURN pair per advertised address.";
    };
  };

  config = lib.mkIf app.enable {
    assertions = [
      {
        assertion = app.netplay.enable -> turn.enable;
        message = "selfhost.apps.romm.netplay.enable needs selfhost.apps.coturn.enable: the credential and the relay addresses come from there.";
      }
      {
        assertion = app.netplay.enable -> turn.advertisedAddresses != [ ];
        message = "selfhost.apps.romm.netplay.enable needs selfhost.apps.coturn.advertisedAddresses: a browser cannot reach a relay nothing advertises.";
      }
    ];

    selfhost = {
      services.romm = {
        displayName = lib.mkDefault "RomM";
        meta.homepage = lib.mkDefault "https://romm.app";
        meta.description = lib.mkDefault "ROM Manager";
        meta.category = lib.mkDefault "media";
        port = lib.mkDefault 8095;
        healthcheck.path = "/api/heartbeat";
        # The worker, scheduler and watcher read the same library, so they get the same guards and notifications.
        systemdServices = units;
        # nginx serves the ROM downloads straight off the library, so it needs the share as well.
        storage.users = [ rommCfg.user ] ++ lib.optional rommCfg.nginx.enable config.services.nginx.user;
        # RomM keeps its local accounts either way, so it federates only where a provider exists.
        access.model = lib.mkDefault (if oidcCfg.active then "oidc" else "native");
        access.allowedGroups = lib.mkIf oidcCfg.active (
          lib.mkDefault [
            config.selfhost.groups.admin
            config.selfhost.groups.users
          ]
        );
        access.oidc = {
          pkce = true;
          callbackURLs = lib.mkDefault [ "${serviceCfg.publicUrl}/api/oauth/openid" ];
          systemd.dependentServices = [ "romm" ];
        };
      };

      internal.listeningPorts = [
        {
          name = "romm/api";
          host = rommCfg.listenAddress;
          inherit (rommCfg) port;
        }
      ];

      # Credentials come from the environment: the `_FILE` convention exists only in upstream's container entrypoint.
      runtimeTemplates."romm.env" = lib.mkIf federated {
        content = ''
          OIDC_CLIENT_ID=${cfg.oidcPlaceholder.romm.id}
          OIDC_CLIENT_SECRET=${cfg.oidcPlaceholder.romm.secret}
        '';
        restartUnits = [ "romm.service" ];
      };

      runtimeTemplates."romm-config.yml" = lib.mkIf secretBearing {
        content = rendered;
        owner = rommCfg.user;
        restartUnits = map (unit: "${unit}.service") units;
      };

      apps.coturn.logins = lib.mkIf app.netplay.enable [ turnLogin ];

      apps.romm.settings = lib.mkIf app.netplay.enable {
        emulatorjs.netplay = {
          enabled = true;
          ice_servers =
            let
              port = toString config.services.coturn.listening-port;
            in
            lib.concatMap (address: [
              { urls = "stun:${address}:${port}"; }
              {
                urls = "turn:${address}:${port}?transport=udp";
                username = turnLogin;
                credential = turn.credential.${turnLogin}.placeholder;
              }
            ]) turn.advertisedAddresses;
        };
      };
    };

    services.romm = {
      enable = true;
      package = lib.mkDefault package;
      nginx.virtualHost = lib.mkDefault serviceCfg.publicHost;
      extraEnvironment = {
        # The vhost is plain HTTP behind the gateway, so upstream would derive both of these wrong from it.
        ROMM_BASE_URL = lib.mkDefault serviceCfg.publicUrl;
        ROMM_SESSION_SECURE_COOKIE = lib.mkDefault (lib.boolToString publicIsTls);
      }
      // lib.optionalAttrs federated {
        OIDC_ENABLED = "true";
        OIDC_PROVIDER = oidcCfg.provider.displayName;
        OIDC_SERVER_APPLICATION_URL = oidcCfg.provider.issuerUrl;
        OIDC_REDIRECT_URI = builtins.head serviceCfg.access.oidc.callbackURLs;
        OIDC_CLAIM_ROLES = lib.mkDefault "groups";
        # The provider already enforces allowedGroups, so RomM only tells admins from everyone else.
        OIDC_ROLE_ADMIN = lib.mkDefault cfg.groups.admin;
        OIDC_ROLE_VIEWER = lib.mkDefault "*";
        # The provider's roles make the first admin, so the wizard is an unauthenticated way to make one.
        DISABLE_SETUP_WIZARD = lib.mkDefault "true";
      };
    };

    # Upstream fixes the path at `/config/config.yml`.
    systemd.tmpfiles.settings = lib.mkIf declarative {
      "20-romm-config"."${rommCfg.dataDir}/config/config.yml"."L+".argument = configPath;
    };

    systemd.services = lib.mkMerge [
      # Left free for the consumer's own credentials; systemd concatenates EnvironmentFile entries.
      (lib.mkIf federated {
        romm.serviceConfig.EnvironmentFile = [ cfg.runtimeTemplates."romm.env".path ];
      })
      # Every unit reads the config; the rendered path carries its own restart triggers.
      (lib.mkIf (declarative && !secretBearing) (
        lib.genAttrs units (_: {
          restartTriggers = [ configFile ];
        })
      ))
    ];

    # Default rather than fixed, so a consumer can replace it. The gateway owns :80, so the vhost binds the registered socket.
    services.nginx.virtualHosts.${rommCfg.nginx.virtualHost}.listen = lib.mkDefault [
      {
        addr = serviceCfg.host;
        inherit (serviceCfg) port;
      }
    ];
  };
}
