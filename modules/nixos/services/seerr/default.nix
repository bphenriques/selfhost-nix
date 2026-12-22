# First-party Seerr app on nixpkgs' `services.seerr`, set up and reconciled by configure.nu.
{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.seerr;
  serviceCfg = cfg.services.seerr;
  seerrCfg = config.services.seerr;
  notify = serviceCfg.integrations.notify;

  seerrUsers = lib.filterAttrs (_: u: u.services.seerr.enable) cfg.users;
  localArrs = lib.filter (name: cfg.apps.${name}.enable) [
    "radarr"
    "sonarr"
  ];

  arrModule =
    displayName:
    lib.types.submodule {
      options = {
        rootFolder = lib.mkOption {
          type = lib.types.str;
          description = "${displayName} root folder new requests go to.";
        };
        qualityProfile = lib.mkOption {
          type = lib.types.str;
          description = "${displayName} quality profile new requests use, by name.";
        };
      };
    };

  arrConfig =
    name: displayName:
    if cfg.apps.${name}.enable then
      {
        name = displayName;
        hostname = cfg.services.${name}.host;
        inherit (cfg.services.${name}) port;
        inherit (app.${name}) rootFolder qualityProfile;
        baseUrl = "";
        externalUrl = cfg.services.${name}.publicUrl;
      }
      // lib.optionalAttrs (name == "radarr") { minimumAvailability = "released"; }
    else
      null;

  configFile = pkgs.writeText "seerr-config.json" (
    builtins.toJSON {
      applicationUrl = serviceCfg.publicUrl;
      jellyfin = {
        hostname = cfg.services.jellyfin.host;
        inherit (cfg.services.jellyfin) port;
      };
      radarr = arrConfig "radarr" "Radarr";
      sonarr = arrConfig "sonarr" "Sonarr";
      users = lib.mapAttrsToList (_: u: {
        inherit (u) username;
        inherit (u.services.seerr.permissions) autoApprove advancedRequests viewRecentlyAdded;
      }) seerrUsers;
      notification =
        if notify.enable then
          {
            serverUrl = cfg.notify.url;
            inherit (notify) topic;
          }
        else
          null;
    }
  );

  seerr-configure = pkgs.writers.writeNuBin "seerr-configure" ./configure.nu;
in
{
  imports = [ ./user.nix ];

  options.selfhost.apps.seerr = {
    enable = lib.mkEnableOption "the first-party Seerr app (media requests, signing in through the local Jellyfin)";

    radarr = lib.mkOption {
      type = arrModule "Radarr";
      description = "Where movie requests go on the local Radarr. Required when `apps.radarr.enable`.";
    };

    sonarr = lib.mkOption {
      type = arrModule "Sonarr";
      description = "Where series requests go on the local Sonarr. Required when `apps.sonarr.enable`.";
    };
  };

  config = lib.mkIf app.enable {
    assertions =
      map
        (name: {
          assertion = options.selfhost.apps.seerr.${name}.isDefined -> cfg.apps.${name}.enable;
          message = "selfhost.apps.seerr.${name} is set but selfhost.apps.${name} is off, so Seerr would ignore it.";
        })
        [
          "radarr"
          "sonarr"
        ]
      ++ [
        {
          assertion = cfg.apps.jellyfin.enable;
          message = "selfhost.apps.seerr signs in through the local Jellyfin: enable selfhost.apps.jellyfin.";
        }
        {
          # Seerr has no OIDC, so people sign in with their Jellyfin password.
          assertion = lib.all (u: u.services.jellyfin.enable && u.services.jellyfin.passwordFile != null) (
            lib.attrValues seerrUsers
          );
          message = "Seerr users sign in with their Jellyfin password: give each a services.jellyfin account with a passwordFile.";
        }
      ];

    selfhost = {
      services.seerr = {
        displayName = lib.mkDefault "Seerr";
        meta.homepage = lib.mkDefault "https://github.com/seerr-team/seerr";
        meta.description = lib.mkDefault "Media Requests";
        meta.category = lib.mkDefault "media";
        port = lib.mkDefault 5055;
        access.model = "native"; # signs in through Jellyfin
        healthcheck.path = "/api/v1/status";
        backup.package = pkgs.writeShellApplication {
          name = "backup-seerr";
          runtimeInputs = [
            pkgs.sqlite
            pkgs.coreutils
          ];
          text = ''
            sqlite3 "${seerrCfg.configDir}/db/db.sqlite3" ".backup '$OUTPUT_DIR/db.sqlite3'"
            cp "${seerrCfg.configDir}/settings.json" "$OUTPUT_DIR/"
          '';
        };
      };

      runtimeSecrets = {
        seerr-api-key.restartUnits = [
          "seerr.service"
          "seerr-configure.service"
        ];
        jellyfin-admin-password.restartUnits = [ "seerr-configure.service" ];
      }
      // lib.genAttrs (map (name: "${name}-api-key") localArrs) (_: {
        restartUnits = [ "seerr-configure.service" ];
      });

      runtimeTemplates."seerr.env" = {
        content = "API_KEY=${cfg.runtimePlaceholder.seerr-api-key}\n";
        restartUnits = [ "seerr.service" ];
      };
    };

    services.seerr = {
      enable = true;
      inherit (serviceCfg) port;
    };

    systemd.services.seerr = {
      environment.HOST = serviceCfg.host; # the module sets only PORT, so it binds every address otherwise
      serviceConfig.EnvironmentFile = cfg.runtimeTemplates."seerr.env".path;
    };

    system.checks = [
      (pkgs.runCommand "seerr-api-contract" { } ''
        ${lib.getExe pkgs.selfhost.api-contract-check} ${seerrCfg.package}/share/seerr-api.yml ${./api-contract.json}
        touch $out
      '')
    ];

    systemd.services.seerr-configure =
      let
        arrUnits = lib.concatMap (name: [
          "${name}.service"
          "${name}-configure.service"
        ]) localArrs;
        notifyUnits = lib.optionals notify.enable cfg.notify.provisioningUnits;
      in
      {
        description = "Reconcile Seerr setup, arr servers, notifications and users";
        # A switch only restarts running units, so a stopped reconcile would never pick up its fix.
        wantedBy = [ "multi-user.target" ];
        after = [
          "seerr.service"
          "jellyfin-configure.service"
        ]
        ++ arrUnits
        ++ notifyUnits;
        wants = arrUnits ++ notifyUnits;
        requires = [ "seerr.service" ];
        partOf = [
          "seerr.service"
          "jellyfin-configure.service"
        ];
        restartTriggers = [
          configFile
          seerr-configure
        ];
        startLimitIntervalSec = 300;
        startLimitBurst = 3;
        environment = {
          SEERR_URL = serviceCfg.url;
          SEERR_CONFIG_FILE = configFile;
        };
        serviceConfig = {
          Type = "oneshot";
          DynamicUser = true;
          LoadCredential = [
            "api-key:${cfg.runtimeSecrets.seerr-api-key.path}"
            "jellyfin-admin-password:${cfg.runtimeSecrets.jellyfin-admin-password.path}"
          ]
          ++ lib.optional cfg.apps.radarr.enable "radarr-api-key:${cfg.apps.radarr.apiKeyFile}"
          ++ lib.optional cfg.apps.sonarr.enable "sonarr-api-key:${cfg.apps.sonarr.apiKeyFile}"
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
        script = lib.getExe seerr-configure;
      };
  };
}
