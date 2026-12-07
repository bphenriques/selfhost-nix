# Cleanuparr app: queue cleanup for the local *arr apps and Transmission, wired and reconciled through its API.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.cleanuparr;
  serviceCfg = cfg.services.cleanuparr;
  notify = serviceCfg.integrations.notify;
  notifyEnabled = notify.enable; # the framework asserts a topic whenever notify is enabled
  passwordSecret = "cleanuparr-provisioner-password";

  configure = pkgs.writers.writeNuBin "cleanuparr-configure" ./configure.nu;

  # Cleanuparr's `version` is the *arr's API major version.
  arrs = lib.filterAttrs (name: _: cfg.apps.${name}.enable) {
    sonarr = {
      name = "Sonarr";
      version = 4;
    };
    radarr = {
      name = "Radarr";
      version = 6;
    };
  };
  arrUnits = name: [
    "${name}.service"
    "${name}-configure.service"
  ];

  reconcileJson = pkgs.writeText "cleanuparr-config.json" (
    builtins.toJSON (
      lib.mapAttrs (name: arr: {
        inherit (arr) name version;
        inherit (cfg.services.${name}) url;
        apiKeyCredential = "${name}-api-key"; # the reconcile runs unprivileged and reads only what it is handed
      }) arrs
      // lib.optionalAttrs cfg.apps.transmission.enable {
        downloadClient = {
          enabled = true;
          name = "Transmission";
          typeName = "Transmission";
          type = "Torrent";
          host = "http://127.0.0.1:${toString cfg.services.transmission.port}";
          urlBase = config.services.transmission.settings.rpc-url or "/transmission/";
        };
      }
      // lib.optionalAttrs (app.failedImportMaxStrikes != null) { inherit (app) failedImportMaxStrikes; }
      // lib.optionalAttrs (app.malwareBlocklistUrl != null) { inherit (app) malwareBlocklistUrl; }
      // lib.optionalAttrs (app.stallRule != null) { inherit (app) stallRule; }
      // lib.optionalAttrs notifyEnabled {
        notification = {
          serverUrl = cfg.notify.url;
          inherit (notify) topic;
          tags = "broom";
        };
      }
    )
  );
in
{
  options.selfhost.apps.cleanuparr = {
    enable = lib.mkEnableOption "the first-party Cleanuparr app (queue cleanup for the local *arr apps and Transmission)";

    failedImportMaxStrikes = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Strikes before a download that fails to import is removed; null leaves the failed-import cleaner off.";
    };

    malwareBlocklistUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Blocklist the malware blocker checks downloads against; null leaves the blocker off.";
    };

    stallRule = lib.mkOption {
      type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
      default = null;
      example = lib.literalExpression ''
        { name = "Stalled"; enabled = true; maxStrikes = 5; privacyType = "Public"; }
      '';
      description = "Stall rule sent to Cleanuparr's API as is, matched by `name`; null leaves stalled downloads alone.";
    };
  };

  config = lib.mkIf app.enable {
    selfhost = {
      services.cleanuparr = {
        displayName = lib.mkDefault "Cleanuparr";
        meta.homepage = lib.mkDefault "https://github.com/Cleanuparr/Cleanuparr";
        meta.description = lib.mkDefault "Queue Cleanup";
        meta.category = lib.mkDefault "downloads";
        port = lib.mkDefault 11011;
        healthcheck.path = "/health";
        access.model = "forwardAuth"; # its own login is the provisioning account's
        access.allowedGroups = lib.mkDefault [ cfg.groups.admin ];
        integrations.homepage.icon = lib.mkDefault "cleanuparr.png";
      };

      # Cleanuparr has no API key: the reconcile logs in as a real account, so one has to exist.
      runtimeSecrets = {
        ${passwordSecret}.restartUnits = [ "cleanuparr-configure.service" ];
      }
      // lib.mapAttrs' (
        name: _: lib.nameValuePair "${name}-api-key" { restartUnits = [ "cleanuparr-configure.service" ]; }
      ) arrs;

      tasks."cleanuparr-configure".systemdServices = [ "cleanuparr-configure" ];
    };

    systemd.services.cleanuparr = {
      description = "Cleanuparr download queue cleanup";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ] ++ lib.optional cfg.apps.transmission.enable "transmission.service";
      wants = [ "network-online.target" ];
      environment = {
        CLEANUPARR_CONFIG_PATH = "%S/cleanuparr";
        PORT = toString serviceCfg.port;
        BIND_ADDRESS = serviceCfg.host;
      };
      serviceConfig = {
        ExecStart = lib.getExe pkgs.cleanuparr;
        DynamicUser = true;
        StateDirectory = "cleanuparr";
        StateDirectoryMode = "0700";
        Restart = "on-failure";
        RestartSec = "10s";
        RestartMaxDelaySec = "5min";
        RestartSteps = 5;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
      };
    };

    systemd.services.cleanuparr-configure = {
      description = "Cleanuparr reconcile (download client, *arr instances, queue cleaner, malware blocker, notification)";
      # Activation only restarts running units, so a reconcile left stopped would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [
        "cleanuparr.service"
      ]
      ++ lib.concatMap arrUnits (lib.attrNames arrs)
      ++ lib.optional (notifyEnabled && cfg.notify.provisioningUnit != null) cfg.notify.provisioningUnit;
      wants =
        lib.concatMap arrUnits (lib.attrNames arrs)
        ++ lib.optional (notifyEnabled && cfg.notify.provisioningUnit != null) cfg.notify.provisioningUnit;
      requires = [ "cleanuparr.service" ];
      partOf = [ "cleanuparr.service" ];
      restartTriggers = [
        reconcileJson
        configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        LoadCredential = [
          "provisioner-password:${cfg.runtimeSecrets.${passwordSecret}.path}"
        ]
        ++ lib.mapAttrsToList (name: _: "${name}-api-key:${cfg.apps.${name}.apiKeyFile}") arrs
        ++ lib.optional notifyEnabled "ntfy-token:${notify.tokenFile}";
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
        CLEANUPARR_URL = serviceCfg.url;
        CLEANUPARR_CONFIG_FILE = reconcileJson;
        CLEANUPARR_CREDENTIALS_FILE = "%d/provisioner-password";
      }
      // lib.optionalAttrs notifyEnabled { NTFY_TOKEN_FILE = "%d/ntfy-token"; };
      script = lib.getExe configure;
    };
  };
}
