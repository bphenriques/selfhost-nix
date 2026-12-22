# Prowlarr app: links the local *arrs and creates declared indexers; anything else is set in its UI.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.prowlarr;
  serviceCfg = cfg.services.prowlarr;
  apiKeySecret = "prowlarr-api-key";
  exporterUnit = "prometheus-exportarr-prowlarr-exporter";

  # Prowlarr's implementation, and the name it lists the application under, per *arr it can link.
  linkedArrs = lib.filterAttrs (name: _: cfg.apps.${name}.enable) {
    radarr = "Radarr";
    sonarr = "Sonarr";
  };
  notify = serviceCfg.integrations.notify;
  # The *arr is connection-tested when its application is saved, and its key must be in place.
  arrUnits = lib.concatMap (name: [
    "${name}.service"
    "${name}-configure.service"
  ]) (lib.attrNames linkedArrs);

  configFile = pkgs.writeText "prowlarr-config.json" (
    builtins.toJSON {
      prowlarrUrl = serviceCfg.url;
      applications = lib.mapAttrsToList (name: implementation: {
        name = implementation;
        inherit implementation;
        baseUrl = cfg.services.${name}.url;
        apiKeyCredential = "${name}-api-key";
      }) linkedArrs;
      inherit (app) indexers;
      notification =
        if notify.enable then
          {
            serverUrl = cfg.notify.url;
            inherit (notify) topic;
            tags = "mag";
          }
        else
          null;
    }
  );
  configure = pkgs.writers.writeNuBin "prowlarr-configure" ./prowlarr-configure.nu;
in
{
  options.selfhost.apps.prowlarr = {
    enable = lib.mkEnableOption "the first-party Prowlarr app (indexer manager), linked to the local Radarr and Sonarr";

    apiKeyFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = cfg.runtimeSecrets.${apiKeySecret}.path;
      defaultText = lib.literalMD "the generated API-key secret path";
      description = "Path to Prowlarr's generated API key, for a consumer reconciler.";
    };

    exporterPort = lib.mkOption {
      type = lib.types.port;
      default = 9711;
      description = "exportarr listen port (localhost) for Prowlarr metrics. Each *arr needs its own: exportarr defaults them all to 9708.";
    };

    indexers = lib.mkOption {
      default = [ ];
      example = [
        {
          name = "1337x";
          definitionName = "1337x";
        }
      ];
      description = "Public indexers to create once, by name. An existing one is left as set in Prowlarr, where indexers needing credentials are added.";
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              description = "Indexer name in Prowlarr, its identity.";
            };
            definitionName = lib.mkOption {
              type = lib.types.str;
              description = "Prowlarr definition (`GET /api/v1/indexer/schema`).";
            };
          };
        }
      );
    };
  };

  config = lib.mkIf app.enable {
    selfhost = {
      services.prowlarr = {
        displayName = lib.mkDefault "Prowlarr";
        meta.homepage = lib.mkDefault "https://prowlarr.com";
        meta.description = lib.mkDefault "Indexer Manager";
        meta.category = lib.mkDefault "downloads";
        port = lib.mkDefault 9696;
        healthcheck.path = "/ping";
        # The unit below sets PROWLARR__AUTH__METHOD=External, so Prowlarr serves no login of its own.
        access.model = "forwardAuth";
        access.allowedGroups = lib.mkDefault [ cfg.groups.admin ];
        # No queue here (an indexer manager imports nothing): health is the whole signal.
        integrations.monitoring = {
          exporters."exportarr-prowlarr" = {
            enable = true;
            listenAddress = "127.0.0.1";
            environment.INTERFACE = "127.0.0.1"; # nixpkgs drops listenAddress; INTERFACE is what exportarr reads
            port = app.exporterPort;
            url = cfg.services.prowlarr.url;
            apiKeyFile = cfg.runtimeSecrets.${apiKeySecret}.path;
            # Default `info` logs a line per upstream HTTP call, i.e. several per scrape, forever.
            environment.LOG_LEVEL = lib.mkDefault "warn";
          };
          scrapeConfigs = [
            {
              job_name = "prowlarr";
              static_configs = [
                {
                  targets = [ "127.0.0.1:${toString app.exporterPort}" ];
                  labels.instance = "prowlarr";
                }
              ];
            }
          ];
          rules = [
            {
              name = "prowlarr";
              rules = [
                {
                  alert = "ProwlarrHealthIssue";
                  # UpdateCheck fires until nixpkgs bumps the package: not actionable from inside the app.
                  expr = "prowlarr_system_health_issues{source!=\"UpdateCheck\"} > 0";
                  "for" = "15m";
                  labels.severity = "warning";
                  annotations.summary = "Prowlarr: {{ $labels.message }}";
                }
                {
                  alert = "ProwlarrCollectorError";
                  expr = "{__name__=~\"prowlarr_.*collector_error\"} > 0";
                  "for" = "15m";
                  labels.severity = "warning";
                  annotations.summary = "Prowlarr metrics collector failing";
                }
              ];
            }
          ];
          systemdOverrides.${exporterUnit} = {
            after = [ "prowlarr.service" ];
            wants = [ "prowlarr.service" ];
          };
        };
      };

      runtimeSecrets = {
        ${apiKeySecret} = {
          # exportarr rejects anything outside `^[a-zA-Z0-9]{20,32}`; the 64-char default never starts it.
          bytes = 16;
          restartUnits = [
            "prowlarr.service"
            # Its key is embedded in every application it linked, so a rotation needs the forced re-sync.
            "prowlarr-configure.service"
          ]
          ++ lib.optional cfg.services.prowlarr.integrations.monitoring.enable "${exporterUnit}.service";
        };
      }
      // lib.genAttrs (map (name: "${name}-api-key") (lib.attrNames linkedArrs)) (_: {
        restartUnits = [ "prowlarr-configure.service" ];
      });
      tasks.prowlarr-configure.systemdServices = [ "prowlarr-configure" ];
      runtimeTemplates."prowlarr.env" = {
        content = "PROWLARR__AUTH__APIKEY=${cfg.runtimePlaceholder.${apiKeySecret}}\n";
        restartUnits = [ "prowlarr.service" ];
      };
    };

    services.prowlarr = {
      enable = true;
      settings.server.port = serviceCfg.port;
      settings.server.bindaddress = "127.0.0.1";
      environmentFiles = [ cfg.runtimeTemplates."prowlarr.env".path ];
    };

    # Indexer manager: talks to APIs, not the filesystem, so no media mount.
    systemd.services.prowlarr = {
      environment = {
        PROWLARR__AUTH__METHOD = "External";
        PROWLARR__LOG__LEVEL = "info";
      };
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = "10s";
        RestartMaxDelaySec = "5min";
        RestartSteps = 5;
      };
    };

    system.checks = [
      (pkgs.runCommand "prowlarr-api-contract" { } ''
        ${lib.getExe pkgs.selfhost.api-contract-check} ${config.services.prowlarr.package.src}/src/Prowlarr.Api.V1/openapi.json ${./prowlarr-api-contract.json}
        touch $out
      '')
    ];

    systemd.services.prowlarr-configure = {
      description = "Reconcile Prowlarr applications, notification and indexers";
      # A switch only restarts running units, so a stopped reconcile would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [ "prowlarr.service" ] ++ arrUnits ++ lib.optionals notify.enable cfg.notify.provisioningUnits;
      requires = [ "prowlarr.service" ];
      wants = arrUnits ++ lib.optionals notify.enable cfg.notify.provisioningUnits;
      partOf = [ "prowlarr.service" ];
      restartTriggers = [
        configFile
        configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      environment = {
        PROWLARR_URL = serviceCfg.url;
        PROWLARR_CONFIG_FILE = configFile;
      };
      serviceConfig = {
        Type = "oneshot";
        # A throwaway user that sees only the keys and token it is handed.
        DynamicUser = true;
        LoadCredential = [
          "api-key:${cfg.runtimeSecrets.${apiKeySecret}.path}"
        ]
        ++ map (name: "${name}-api-key:${cfg.apps.${name}.apiKeyFile}") (lib.attrNames linkedArrs)
        ++ lib.optional notify.enable "ntfy-token:${notify.tokenFile}";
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
      script = lib.getExe configure;
    };
  };
}
