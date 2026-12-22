# First-party Jellyfin app. Traps in README.md.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  app = config.selfhost.apps.jellyfin;
  serviceCfg = config.selfhost.services.jellyfin;

  enabledUsers = lib.filterAttrs (_: u: u.services.jellyfin.enable) config.selfhost.users;

  configFile = pkgs.writeText "jellyfin-config.json" (
    builtins.toJSON {
      inherit (app)
        serverName
        startup
        branding
        encoding
        trickplay
        libraries
        ;
      # Loopback only, behind the local proxy, whose forwarded headers name the real client.
      network = {
        LocalNetworkAddresses = [ serviceCfg.host ];
        KnownProxies = [ "127.0.0.1" ];
      };
      users = lib.mapAttrsToList (username: u: {
        inherit username;
        # A credential name, since the reconcile runs unprivileged and reads only what it is handed.
        passwordCredential = if u.services.jellyfin.passwordFile == null then null else "password-${username}";
        policy = app.defaultPolicy // u.services.jellyfin.policy;
      }) enabledUsers;
    }
  );

  jellyfin-configure = pkgs.writers.writeNuBin "jellyfin-configure" ./configure.nu;

  libraryModule = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "Library name in Jellyfin; also its reconcile identity, so renaming creates a second one.";
      };
      collectionType = lib.mkOption {
        type = lib.types.enum [
          "unknown"
          "movies"
          "tvshows"
          "music"
          "musicvideos"
          "trailers"
          "homevideos"
          "boxsets"
          "books"
          "photos"
          "livetv"
          "playlists"
          "folders"
        ];
        example = "movies";
        description = "Jellyfin collection type. Closed set, so a typo fails evaluation rather than the library create.";
      };
      locations = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "Directories this library scans. Reconciled, so moving a path moves the library.";
      };
      options = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        example = {
          EnableRealtimeMonitor = false;
        };
        description = "Fields merged into this library's Jellyfin LibraryOptions, applied verbatim.";
      };
    };
  };
in
{
  imports = [ ./user.nix ];

  options.selfhost.apps.jellyfin = {
    enable = lib.mkEnableOption "the first-party Jellyfin app (media server)";

    serverName = lib.mkOption {
      type = lib.types.str;
      default = serviceCfg.displayName;
      defaultText = lib.literalMD "the service's `displayName`";
      description = "Server name Jellyfin reports to clients.";
    };

    startup = {
      uiCulture = lib.mkOption {
        type = lib.types.str;
        default = "en-US";
        description = "Interface culture, applied once by the startup wizard.";
      };
      metadataCountryCode = lib.mkOption {
        type = lib.types.str;
        default = "US";
        description = "Metadata country code, applied once by the startup wizard.";
      };
      preferredMetadataLanguage = lib.mkOption {
        type = lib.types.str;
        default = "en";
        description = "Preferred metadata language, applied once by the startup wizard.";
      };
    };

    libraries = lib.mkOption {
      type = lib.types.listOf libraryModule;
      default = [ ];
      description = "Libraries to create and keep pointed at their directories.";
    };

    defaultPolicy = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        EnableSubtitleManagement = true;
      };
      description = "Policy fields applied to every account, under each user's own `policy`. The baseline most deployments want the same for everyone.";
    };

    branding = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Fields merged into Jellyfin's branding configuration. Merged, not replaced, so a login disclaimer owned by an SSO plugin survives.";
    };

    encoding = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      example = {
        TonemappingAlgorithm = "bt2390";
      };
      description = "EncodingOptions merged onto what Jellyfin holds. Never combine with `services.jellyfin.transcoding` (see its README).";
    };

    trickplay = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Fields merged into Jellyfin's trickplay options.";
    };
  };

  config = lib.mkIf app.enable {
    selfhost = {
      services.jellyfin = {
        displayName = lib.mkDefault "Jellyfin";
        meta.homepage = lib.mkDefault "https://jellyfin.org";
        meta.description = lib.mkDefault "Media Player";
        meta.category = lib.mkDefault "media";
        port = 8096; # network.xml holds the port and nothing here writes it, so an override could not follow
        healthcheck.path = "/health";
        storage.users = [ config.services.jellyfin.user ];
        access.model = "native"; # native apps cannot pass a forward-auth gateway
      };

      # Never reconciled after the wizard, so a lost file fails loudly. Restore it or reset the password in Jellyfin.
      runtimeSecrets.jellyfin-admin-password.requiredBy = [ "jellyfin-configure.service" ];
    };

    services.jellyfin.enable = true;

    systemd.services.jellyfin-configure = {
      description = "Reconcile Jellyfin settings, libraries and accounts";
      # Activation only restarts running units, so a reconcile left stopped would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [ "jellyfin.service" ];
      requires = [ "jellyfin.service" ];
      partOf = [ "jellyfin.service" ];
      restartTriggers = [
        configFile
        jellyfin-configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = 600;
        DynamicUser = true;
        LoadCredential = [
          "admin-password:${config.selfhost.runtimeSecrets.jellyfin-admin-password.path}"
        ]
        ++ lib.mapAttrsToList (username: u: "password-${username}:${u.services.jellyfin.passwordFile}") (
          lib.filterAttrs (_: u: u.services.jellyfin.passwordFile != null) enabledUsers
        );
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
        JELLYFIN_URL = serviceCfg.url;
        JELLYFIN_ADMIN_USERNAME = "admin";
        JELLYFIN_ADMIN_PASSWORD_FILE = "%d/admin-password";
        JELLYFIN_CONFIG_FILE = configFile;
      };
      script = lib.getExe jellyfin-configure;
    };
  };
}
