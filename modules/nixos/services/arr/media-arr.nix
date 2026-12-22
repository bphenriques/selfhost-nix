# Builder for Radarr/Sonarr: framework wiring plus an idempotent reconcile. Quality profiles are acquisition, left to the consumer.
{
  name,
  displayName,
  description,
  homepage,
  defaultPort,
  icon,
  notifyTags,
  backupResource, # { path = "movie"|"series"; file = "movies.json"; }: the library list to snapshot
  unmonitorDeletedField, # mediamanagement key for "unmonitor deleted"; differs per arr
  categoryField, # Transmission download-client field naming the category; differs per arr
  openApiPath, # the API v3 OpenAPI document inside the package source
  defaultExporterPort,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.${name};
  serviceCfg = cfg.services.${name};
  apiKeySecret = "${name}-api-key";
  envPrefix = lib.toUpper name;
  exporterUnit = "prometheus-exportarr-${name}-exporter";

  configure = pkgs.writers.writeNuBin "${name}-configure" ./configure.nu;

  # One contract for both *arrs, plus the media-management key that differs between them.
  contract = lib.importJSON ./arr-api-contract.json;
  mediaManagementPut = "put /api/v3/config/mediamanagement/{id}";
  contractFile = pkgs.writeText "${name}-api-contract.json" (
    builtins.toJSON (
      lib.recursiveUpdate contract {
        sends.${mediaManagementPut} = contract.sends.${mediaManagementPut} ++ [ unmonitorDeletedField ];
      }
    )
  );

  notifyEnabled = serviceCfg.integrations.notify.enable && serviceCfg.integrations.notify.topic != null;

  # The local Transmission app links itself; a declared client of the same name wins.
  transmissionClient =
    lib.optional (cfg.apps.transmission.enable && !lib.any (c: c.name == "Transmission") app.downloadClients)
      {
        name = "Transmission";
        implementation = "Transmission";
        protocol = "torrent";
        fields = {
          inherit (cfg.services.transmission) host port;
          urlBase = config.services.transmission.settings.rpc-url or "/transmission/";
          ${categoryField} = name;
        };
      };
  downloadClients = app.downloadClients ++ transmissionClient;
  # The *arr connection-tests a client on save, so the reconcile waits for it.
  clientUnits = app.configureAfter ++ lib.optional (transmissionClient != [ ]) "transmission.service";

  configJson = pkgs.writeText "${name}-arr-config.json" (
    builtins.toJSON (
      {
        rootFolders = map (r: { inherit (r) path; }) app.rootFolders;
        downloadClients = map (c: {
          inherit (c)
            name
            implementation
            protocol
            fields
            ;
        }) downloadClients;
      }
      // lib.optionalAttrs (app.delayProfile != null) { inherit (app) delayProfile; }
      // {
        mediaManagement = {
          field = unmonitorDeletedField;
          inherit (app.mediaManagement) unmonitorDeleted;
        };
      }
      // lib.optionalAttrs notifyEnabled {
        notification = {
          serverUrl = cfg.notify.url;
          topic = serviceCfg.integrations.notify.topic;
          tags = notifyTags;
          onImport = app.notifyOnImport;
        };
      }
    )
  );
in
{
  options.selfhost.apps.${name} = {
    enable = lib.mkEnableOption "the first-party ${displayName} app (media automation; ingress + auth + secrets wired, zero acquisition config)";

    apiKeyFile = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = cfg.runtimeSecrets.${apiKeySecret}.path;
      defaultText = lib.literalMD "the generated API-key secret path";
      description = "Path to ${displayName}'s generated API key, for a consumer reconciler (e.g. recyclarr).";
    };

    exporterPort = lib.mkOption {
      type = lib.types.port;
      default = defaultExporterPort;
      description = "exportarr listen port (localhost) for ${displayName} metrics. Each *arr needs its own: exportarr defaults them all to 9708.";
    };

    rootFolders = lib.mkOption {
      default = [ ];
      description = "Root library folders to ensure. Paths only: storage/protocol-agnostic.";
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            path = lib.mkOption {
              type = lib.types.str;
              description = "Library path (must exist on disk; typically a selfhost storage mount).";
            };
          };
        }
      );
    };

    downloadClients = lib.mkOption {
      default = [ ];
      description = "Download clients to register, by name; others set in ${displayName} are left alone. With `apps.transmission.enable`, a \"Transmission\" client is added unless one is declared here.";
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              description = "Client name in ${displayName}.";
            };
            implementation = lib.mkOption {
              type = lib.types.str;
              description = ''The *arr download-client implementation (e.g. "Transmission", "Sabnzbd"). No default: you choose.'';
            };
            protocol = lib.mkOption {
              type = lib.types.enum [
                "torrent"
                "usenet"
              ];
              description = "Client protocol.";
            };
            fields = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = { };
              description = "Implementation-specific fields passed through to the client schema (host, port, category, …).";
            };
          };
        }
      );
    };

    delayProfile = lib.mkOption {
      default = null;
      description = "Optional default delay profile. Null = leave ${displayName}'s own default untouched. Carries the protocol preference: acquisition taste, no framework default.";
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            enableUsenet = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Whether this profile may grab usenet releases.";
            };
            enableTorrent = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Whether this profile may grab torrent releases.";
            };
            preferredProtocol = lib.mkOption {
              type = lib.types.enum [
                "torrent"
                "usenet"
              ];
              description = "Protocol preference.";
            };
            usenetDelay = lib.mkOption {
              type = lib.types.int;
              default = 0;
              description = "Minutes to hold a usenet release before grabbing it, letting a better one appear first.";
            };
            torrentDelay = lib.mkOption {
              type = lib.types.int;
              default = 0;
              description = "Minutes to hold a torrent release before grabbing it, letting a better one appear first.";
            };
            bypassIfHighestQuality = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Grab immediately, ignoring the delays above, when the release already meets the highest wanted quality.";
            };
          };
        }
      );
    };

    mediaManagement.unmonitorDeleted = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Unmonitor an item when its file disappears. Off by default: an unmounted or half-restored share is indistinguishable from a deleted library, so one rescan unmonitors everything.";
    };

    notifyOnImport = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Notify on import or upgrade. Turn off when something downstream already announces arrivals. Failures always notify.";
    };

    configureAfter = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "sabnzbd.service" ];
      description = "Extra units the reconcile must start after and want. ${displayName} connection-tests a download client on save, so order this after a declared client's service. The linked Transmission is ordered already.";
    };
  };

  config = lib.mkIf app.enable {
    selfhost = {
      services.${name} = {
        displayName = lib.mkDefault displayName;
        meta.description = lib.mkDefault description;
        meta.homepage = lib.mkDefault homepage;
        meta.category = lib.mkDefault "downloads";
        port = lib.mkDefault defaultPort;
        healthcheck.path = "/ping";
        storage.users = [ config.services.${name}.user ];
        # The unit below sets AUTH__METHOD=External, so ${displayName} serves no login of its own.
        access.model = "forwardAuth";
        access.allowedGroups = lib.mkDefault [ cfg.groups.admin ];
        integrations.homepage.icon = lib.mkDefault icon;
        integrations.monitoring = {
          exporters."exportarr-${name}" = {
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
              job_name = name;
              static_configs = [
                {
                  targets = [ "127.0.0.1:${toString app.exporterPort}" ];
                  labels.instance = name;
                }
              ];
            }
          ];
          rules = [
            {
              inherit name;
              rules = [
                {
                  alert = "${displayName}HealthIssue";
                  # UpdateCheck fires until nixpkgs bumps the package: not actionable from inside the app.
                  expr = "${name}_system_health_issues{source!=\"UpdateCheck\"} > 0";
                  "for" = "15m";
                  labels.severity = "warning";
                  annotations.summary = "${displayName}: {{ $labels.message }}";
                }
                {
                  # Never completes, so the client is never told to remove it.
                  alert = "${displayName}QueueStuck";
                  expr = "${name}_queue_total{download_status=~\"warning|error\"} > 0";
                  "for" = "2h";
                  labels.severity = "warning";
                  annotations.summary = "${displayName} queue stuck ({{ $labels.download_state }})";
                }
                {
                  alert = "${displayName}CollectorError";
                  expr = "{__name__=~\"${name}_.*collector_error\"} > 0";
                  "for" = "15m";
                  labels.severity = "warning";
                  annotations.summary = "${displayName} metrics collector failing";
                }
              ];
            }
          ];
          systemdOverrides.${exporterUnit} = {
            after = [ "${name}.service" ];
            wants = [ "${name}.service" ];
          };
        };
        backup = {
          after = [ "${name}.service" ];
          package = pkgs.writeShellApplication {
            name = "backup-${name}";
            runtimeInputs = [ pkgs.curl ];
            text = ''
              key="$(cat "${cfg.runtimeSecrets.${apiKeySecret}.path}")"
              # printf is a builtin, so the key never reaches an argv.
              printf 'header = "X-Api-Key: %s"\n' "$key" | curl --config - --fail --silent --show-error --location \
                --output "$OUTPUT_DIR/${backupResource.file}" \
                "${serviceCfg.url}/api/v3/${backupResource.path}"
            '';
          };
        };
      };

      runtimeSecrets.${apiKeySecret} = {
        # exportarr rejects anything outside `^[a-zA-Z0-9]{20,32}`; the 64-char default never starts it.
        bytes = 16;
        restartUnits = [
          "${name}.service"
          "${name}-configure.service"
        ]
        # restartUnits declares unit ordering, so naming an uninstantiated exporter leaves a stub unit.
        ++ lib.optional serviceCfg.integrations.monitoring.enable "${exporterUnit}.service";
      };
      runtimeTemplates."${name}.env" = {
        content = "${envPrefix}__AUTH__APIKEY=${cfg.runtimePlaceholder.${apiKeySecret}}\n";
        restartUnits = [ "${name}.service" ];
      };

      # A broken library config is otherwise silent; notify stays off until a topic is named.
      tasks."${name}-configure".systemdServices = [ "${name}-configure" ];
    };

    services.${name} = {
      enable = true;
      settings.server.port = serviceCfg.port;
      settings.server.bindaddress = serviceCfg.host;
      environmentFiles = [ cfg.runtimeTemplates."${name}.env".path ];
    };

    systemd.services.${name} = {
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = {
        "${envPrefix}__AUTH__METHOD" = "External"; # trust the forward-auth identity header; no login UI
        "${envPrefix}__LOG__LEVEL" = "info";
      };
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = "10s";
        RestartMaxDelaySec = "5min";
        RestartSteps = 5;
        StateDirectoryMode = "0700"; # nixpkgs' sonarr leaves its StateDirectory, and the API key in it, world-readable
      };
    };

    system.checks = [
      (pkgs.runCommand "${name}-api-contract" { } ''
        ${lib.getExe pkgs.selfhost.api-contract-check} ${config.services.${name}.package.src}/${openApiPath} ${contractFile}
        touch $out
      '')
    ];

    systemd.services."${name}-configure" = {
      description = "${displayName} reconcile (root folders, download clients, notify)";
      # Activation only restarts running units, so a reconcile left stopped would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [
        "${name}.service"
      ]
      ++ clientUnits
      ++ lib.optionals notifyEnabled cfg.notify.provisioningUnits;
      requires = [ "${name}.service" ];
      wants = clientUnits ++ lib.optionals notifyEnabled cfg.notify.provisioningUnits;
      partOf = [ "${name}.service" ];
      restartTriggers = [
        configJson
        configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      serviceConfig = {
        Type = "oneshot";
        # A throwaway user that sees only its own key and token, not every secret on the host.
        DynamicUser = true;
        LoadCredential = [
          "api-key:${cfg.runtimeSecrets.${apiKeySecret}.path}"
        ]
        ++ lib.optional notifyEnabled "ntfy-token:${serviceCfg.integrations.notify.tokenFile}";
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
        ARR_NAME = displayName;
        ARR_URL = serviceCfg.url;
        ARR_API_KEY_FILE = "%d/api-key";
        ARR_CONFIG_FILE = configJson;
      }
      // lib.optionalAttrs notifyEnabled {
        NTFY_TOKEN_FILE = "%d/ntfy-token";
      };
      script = lib.getExe configure;
    };
  };
}
