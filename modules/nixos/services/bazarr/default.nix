# Bazarr app: framework wiring plus an idempotent reconcile. Providers and their credentials are acquisition, left to `services.bazarr.settings`.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.bazarr;
  serviceCfg = cfg.services.bazarr;
  apiKeySecret = "bazarr-api-key";
  exporterUnit = "prometheus-exportarr-bazarr-exporter";

  configure = pkgs.writers.writeNuBin "bazarr-configure" ./configure.nu;

  linkedArrs = lib.filter (name: cfg.apps.${name}.enable) [
    "sonarr"
    "radarr"
  ];

  arrSettings =
    name:
    let
      linked = cfg.apps.${name}.enable;
    in
    {
      general."use_${name}" = linked;
    }
    // lib.optionalAttrs linked {
      ${name} = {
        ip = cfg.services.${name}.host;
        inherit (cfg.services.${name}) port;
        base_url = "/";
        ssl = false;
        apikey._secret = cfg.apps.${name}.apiKeyFile;
      };
    };

  reconcileJson = pkgs.writeText "bazarr-config.json" (
    builtins.toJSON {
      inherit (app) languageProfiles defaultProfile;
    }
  );

in
{
  options.selfhost.apps.bazarr = {
    enable = lib.mkEnableOption "the first-party Bazarr app (subtitle automation; wiring + reconcile, no providers)";

    exporterPort = lib.mkOption {
      type = lib.types.port;
      default = 9712;
      description = "exportarr listen port (localhost) for Bazarr metrics.";
    };

    apiKeyFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = cfg.runtimeSecrets.${apiKeySecret}.path;
      defaultText = lib.literalMD "the generated API-key secret path";
      description = "Path to Bazarr's generated API key.";
    };

    languageProfiles = lib.mkOption {
      default = [ ];
      description = "Language profiles to ensure, by name. Profiles made in Bazarr, or dropped from here, are left as they are. None ship, and without one Bazarr downloads nothing.";
      example = lib.literalExpression ''
        [ { name = "English"; languages = [ "en" ]; cutoff = "en"; } ]
      '';
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              description = "Profile name.";
            };
            languages = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "Two-letter language codes to search for, in priority order.";
            };
            cutoff = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Language that ends the search once found; null keeps searching for all of them.";
            };
          };
        }
      );
    };

    defaultProfile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Profile name applied to newly-added series and movies. Null leaves new media unassigned (nothing is fetched for it).";
    };
  };

  config = lib.mkIf app.enable {
    assertions = [
      {
        assertion = app.defaultProfile == null || lib.any (p: p.name == app.defaultProfile) app.languageProfiles;
        message = "selfhost.apps.bazarr.defaultProfile '${toString app.defaultProfile}' is not one of languageProfiles.";
      }
    ];

    selfhost = {
      services.bazarr = {
        displayName = lib.mkDefault "Bazarr";
        meta.homepage = lib.mkDefault "https://www.bazarr.media";
        meta.description = lib.mkDefault "Subtitles";
        meta.category = lib.mkDefault "downloads";
        port = lib.mkDefault 6767;
        healthcheck.path = "/api/system/ping";
        storage.users = [ config.services.bazarr.user ];
        access.model = "forwardAuth"; # Bazarr ships no login of its own
        access.allowedGroups = lib.mkDefault [ cfg.groups.admin ];
        integrations.homepage.icon = lib.mkDefault "bazarr.svg";
        integrations.monitoring = {
          exporters."exportarr-bazarr" = {
            enable = true;
            listenAddress = "127.0.0.1";
            environment.INTERFACE = "127.0.0.1"; # nixpkgs drops listenAddress; INTERFACE is what exportarr reads
            port = app.exporterPort;
            inherit (serviceCfg) url;
            apiKeyFile = cfg.runtimeSecrets.${apiKeySecret}.path;
            # Default `info` logs a line per upstream HTTP call, i.e. several per scrape, forever.
            environment.LOG_LEVEL = lib.mkDefault "warn";
          };
          scrapeConfigs = [
            {
              job_name = "bazarr";
              static_configs = [
                {
                  targets = [ "127.0.0.1:${toString app.exporterPort}" ];
                  labels.instance = "bazarr";
                }
              ];
            }
          ];
          rules = [
            {
              name = "bazarr";
              rules = [
                {
                  alert = "BazarrHealthIssue";
                  expr = "bazarr_system_health_issues > 0";
                  "for" = "15m";
                  labels.severity = "warning";
                  annotations.summary = "Bazarr: {{ $labels.message }}";
                }
                {
                  alert = "BazarrCollectorError";
                  expr = "{__name__=~\"bazarr_.*collector_error\"} > 0";
                  "for" = "15m";
                  labels.severity = "warning";
                  annotations.summary = "Bazarr metrics collector failing";
                }
              ];
            }
          ];
          systemdOverrides.${exporterUnit} = {
            after = [ "bazarr.service" ];
            wants = [ "bazarr.service" ];
          };
        };
        backup = {
          after = [ "bazarr.service" ];
          package = pkgs.writeShellApplication {
            name = "backup-bazarr";
            runtimeInputs = [ pkgs.sqlite ];
            # Subtitles live beside the media; only the profile/assignment state needs a snapshot.
            text = ''
              sqlite3 "${config.services.bazarr.dataDir}/db/bazarr.db" ".backup '$OUTPUT_DIR/bazarr.db'"
            '';
          };
        };
      };

      runtimeSecrets.${apiKeySecret} = {
        # 32 hex chars: exportarr rejects anything outside `^[a-zA-Z0-9]{20,32}$`.
        bytes = 16;
        restartUnits = [
          "bazarr.service"
          "bazarr-configure.service"
        ]
        ++ lib.optional serviceCfg.integrations.monitoring.enable "${exporterUnit}.service";
      };

      # A Bazarr with no language profile silently fetches nothing; notify stays off until a topic is named.
      tasks."bazarr-configure".systemdServices = [ "bazarr-configure" ];
    };

    services.bazarr = {
      enable = true;
      settings = lib.mkMerge [
        {
          general = {
            inherit (serviceCfg) port;
            ip = "127.0.0.1"; # no --ip flag exists; ingress is the only intended entrypoint
          };
          auth = {
            apikey._secret = cfg.runtimeSecrets.${apiKeySecret}.path;
            type = null; # no login page: forward-auth in front of the app is the gate
          };
        }
        (arrSettings "sonarr")
        (arrSettings "radarr")
      ];
    };

    systemd.services.bazarr = {
      after = [ "network-online.target" ] ++ map (name: "${name}.service") linkedArrs;
      wants = [ "network-online.target" ];
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = "10s";
        RestartMaxDelaySec = "5min";
        RestartSteps = 5;
      };
    };

    systemd.services.bazarr-configure = {
      description = "Bazarr reconcile (language profiles)";
      # Activation only restarts running units, so a reconcile left stopped would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [ "bazarr.service" ];
      requires = [ "bazarr.service" ];
      partOf = [ "bazarr.service" ];
      restartTriggers = [
        reconcileJson
        configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        LoadCredential = [ "api-key:${cfg.runtimeSecrets.${apiKeySecret}.path}" ];
        RemainAfterExit = true;
        TimeoutStartSec = 600;
        Restart = "on-failure";
        RestartSec = 10;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
      };
      environment = {
        BAZARR_URL = serviceCfg.url;
        BAZARR_API_KEY_FILE = "%d/api-key";
        BAZARR_CONFIG_FILE = reconcileJson;
      };
      script = lib.getExe configure;
    };
  };
}
