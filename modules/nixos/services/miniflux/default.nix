# First-party Miniflux app: an OIDC-fronted RSS reader; per-user settings reconciled via configure.nu.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  app = config.selfhost.apps.miniflux;
  serviceCfg = config.selfhost.services.miniflux;
  oidcCfg = config.selfhost.auth.oidc;

  # OIDC users get a Miniflux account on first login; their freeform settings are reconciled.
  enabledUsers = lib.filterAttrs (_: u: u.auth.oidc.enable) config.selfhost.users;
  usersFile = pkgs.writeText "miniflux-users.json" (
    builtins.toJSON (
      lib.mapAttrsToList (username: u: {
        inherit username;
        settings = u.services.miniflux.settings;
      }) enabledUsers
    )
  );

  miniflux-configure = pkgs.writers.writeNuBin "miniflux-configure" ./configure.nu;
in
{
  imports = [ ./user.nix ];

  options.selfhost.apps.miniflux.enable = lib.mkEnableOption "the first-party Miniflux app (RSS reader with OIDC login)";

  config = lib.mkIf app.enable {
    selfhost = {
      services.miniflux = {
        displayName = lib.mkDefault "Miniflux";
        meta.homepage = lib.mkDefault "https://miniflux.app";
        meta.description = lib.mkDefault "RSS Reader";
        meta.category = lib.mkDefault "productivity";
        port = lib.mkDefault 8081;
        access.allowedGroups = lib.mkIf oidcCfg.active (lib.mkDefault [ config.selfhost.groups.admin ]);
        healthcheck.path = "/healthcheck";
        # Miniflux keeps its local admin either way, so it federates only where a provider exists.
        access.model = lib.mkDefault (if oidcCfg.active then "oidc" else "native");
        access.oidc.pkce = true;
        access.oidc.systemd.dependentServices = [ "miniflux" ];
      };

      # Bootstrap admin: auto-generated random password (root-readable), rarely used since login is OIDC.
      runtimeSecrets.miniflux-admin-password.requiredBy = [
        "miniflux.service"
        "miniflux-configure.service"
      ];
      runtimeTemplates."miniflux-admin-credentials.env" = {
        content = ''
          ADMIN_USERNAME=admin
          ADMIN_PASSWORD=${config.selfhost.runtimePlaceholder.miniflux-admin-password}
        '';
        restartUnits = [ "miniflux.service" ];
      };
    };

    services.miniflux = {
      enable = true;
      # Database left to nixpkgs' default, so an external Postgres composes cleanly.
      adminCredentialsFile = config.selfhost.runtimeTemplates."miniflux-admin-credentials.env".path;
      config = {
        LISTEN_ADDR = "${serviceCfg.host}:${toString serviceCfg.port}";
        BASE_URL = serviceCfg.publicUrl;
        RUN_MIGRATIONS = true;
        CREATE_ADMIN = true;
        DISABLE_LOCAL_AUTH = 0; # keep the local admin able to log in alongside OIDC
      }
      // lib.optionalAttrs (serviceCfg.access.model == "oidc") {
        OAUTH2_USER_CREATION = 1;
        OAUTH2_PROVIDER = "oidc";
        OAUTH2_REDIRECT_URL = builtins.head serviceCfg.access.oidc.callbackURLs;
        OAUTH2_OIDC_DISCOVERY_ENDPOINT = oidcCfg.provider.issuerUrl;
        OAUTH2_OIDC_PROVIDER_NAME = oidcCfg.provider.displayName;
        OAUTH2_CLIENT_ID_FILE = serviceCfg.access.oidc.id.file;
        OAUTH2_CLIENT_SECRET_FILE = serviceCfg.access.oidc.secret.file;
        # Admin follows the admin group, set at account creation and on every sign-in.
        OAUTH2_ADDITIONAL_SCOPES = "groups";
        OAUTH2_GROUP_CLAIM = "groups";
        OAUTH2_ADMIN_GROUP = config.selfhost.groups.admin;
      };
    };

    systemd.services.miniflux.serviceConfig.SupplementaryGroups = lib.optionals (
      serviceCfg.access.model == "oidc"
    ) serviceCfg.access.oidc.systemd.supplementaryGroups;
    systemd.services.miniflux-dbsetup.serviceConfig.RemainAfterExit = true; # oneshot must stay active to satisfy start-limit

    systemd.services.miniflux-configure = {
      description = "Reconcile per-user Miniflux settings";
      # A switch only restarts running units, so a stopped reconcile would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [ "miniflux.service" ];
      requires = [ "miniflux.service" ];
      partOf = [ "miniflux.service" ];
      restartTriggers = [
        usersFile
        miniflux-configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        LoadCredential = [ "admin-password:${config.selfhost.runtimeSecrets.miniflux-admin-password.path}" ];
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
        MINIFLUX_URL = serviceCfg.url;
        MINIFLUX_ADMIN_USERNAME = "admin";
        MINIFLUX_ADMIN_PASSWORD_FILE = "%d/admin-password";
        MINIFLUX_USERS_FILE = usersFile;
      };
      script = lib.getExe miniflux-configure;
    };
  };
}
