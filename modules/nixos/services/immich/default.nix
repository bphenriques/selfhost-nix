# First-party Immich app. Traps in README.md.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  app = config.selfhost.apps.immich;
  serviceCfg = config.selfhost.services.immich;
  oidcCfg = config.selfhost.auth.oidc;

  enabledUsers = lib.filterAttrs (_: u: u.services.immich.enable) config.selfhost.users;

  users = lib.mapAttrsToList (_: u: {
    inherit (u) email name;
    inherit (u.services.immich) passwordFile storageLabel;
    isAdmin = u.services.immich.admin;
    quotaSizeInBytes = u.services.immich.quotaBytes;
    # A handed-out bootstrap password is meant to be replaced by its owner.
    shouldChangePassword = u.services.immich.passwordFile != null;
  }) enabledUsers;

  libraries = lib.concatLists (
    lib.mapAttrsToList (_: u: map (l: l // { ownerEmail = u.email; }) u.services.immich.libraries) enabledUsers
  );

  importPaths = lib.unique (lib.concatMap (l: l.importPaths) libraries);

  configFile = pkgs.writeText "immich-config.json" (
    builtins.toJSON {
      admin = {
        email = "admin@immich.local";
        name = "Immich Admin";
        passwordFile = config.selfhost.runtimeSecrets.immich-admin-password.path;
      };
      inherit users libraries;
    }
  );

  immich-configure = pkgs.writers.writeNuBin "immich-configure" ./configure.nu;
in
{
  imports = [ ./user.nix ];

  options.selfhost.apps.immich.enable = lib.mkEnableOption "the first-party Immich app (photo and video library)";

  config = lib.mkIf app.enable {
    selfhost = {
      services.immich = {
        displayName = lib.mkDefault "Immich";
        meta.homepage = lib.mkDefault "https://immich.app";
        meta.description = lib.mkDefault "Photo & Video Gallery";
        meta.category = lib.mkDefault "media";
        port = lib.mkDefault 2283;
        healthcheck.path = "/api/server/ping";
        systemdServices = [ "immich-server" ];
        storage.users = [ config.services.immich.user ];
        # Immich has its own login, so it federates only when a provider exists.
        access.model = lib.mkDefault (if config.selfhost.auth.oidc.active then "oidc" else "native");
        # Guests opt in: an Immich account holds a person's photos.
        access.allowedGroups = lib.mkIf config.selfhost.auth.oidc.active (
          lib.mkDefault [
            config.selfhost.groups.admin
            config.selfhost.groups.users
          ]
        );
        access.oidc = {
          pkce = true;
          callbackURLs = lib.mkDefault [
            "${serviceCfg.publicUrl}/auth/login"
            "${serviceCfg.publicUrl}/user-settings"
            "app.immich:///oauth-callback"
          ];
          systemd.dependentServices = [ "immich-server" ];
        };
      };

      # Never reconciled after sign-up, so a lost file fails loudly. Restore it or reset the password in Immich.
      runtimeSecrets.immich-admin-password = {
        owner = config.services.immich.user;
        restartUnits = [ "immich-configure.service" ];
      };
    };

    services.immich = {
      enable = true;
      inherit (serviceCfg) host port;
      # Storage and tuning stay at the nixpkgs defaults for the consumer to set.
      settings = {
        server.externalDomain = lib.mkDefault serviceCfg.publicUrl;
      }
      // lib.optionalAttrs (serviceCfg.access.model == "oidc") {
        oauth = {
          enabled = true;
          inherit (oidcCfg.provider) issuerUrl;
          clientId._secret = serviceCfg.access.oidc.id.file;
          clientSecret._secret = serviceCfg.access.oidc.secret.file;
          scope = lib.mkDefault "openid email profile";
          signingAlgorithm = lib.mkDefault oidcCfg.provider.signingAlgorithm;
          buttonText = lib.mkDefault "Login with ${oidcCfg.provider.displayName}";
          # OIDC only authenticates: Immich links a login to the declared account by email.
          autoRegister = lib.mkDefault false;
          autoLaunch = lib.mkDefault false;
        };
      };
    };

    systemd.services.immich-server.serviceConfig = {
      # Immich writes sidecars and thumbnails beside the originals it imports.
      ReadWritePaths = importPaths;
    }
    // lib.optionalAttrs (serviceCfg.access.model == "oidc") {
      SupplementaryGroups = serviceCfg.access.oidc.systemd.supplementaryGroups;
    };

    system.checks = [
      (pkgs.runCommand "immich-api-contract" { } ''
        ${lib.getExe pkgs.selfhost.api-contract-check} ${config.services.immich.package.src}/open-api/immich-openapi-specs.json ${./api-contract.json}
        touch $out
      '')
    ];

    systemd.services.immich-configure = {
      description = "Reconcile Immich accounts and external libraries";
      # A switch only restarts running units, so a stopped reconcile would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [ "immich-server.service" ];
      requires = [ "immich-server.service" ];
      partOf = [ "immich-server.service" ];
      restartTriggers = [
        configFile
        immich-configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = 600;
        User = config.services.immich.user;
        Group = config.services.immich.group;
        Restart = "on-failure";
        RestartSec = 10;
        # No filesystem sandbox: it runs as the immich user, whose home and caches upstream places.
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
      };
      environment = {
        IMMICH_URL = serviceCfg.url;
        IMMICH_CONFIG_FILE = configFile;
      };
      script = lib.getExe immich-configure;
    };
  };
}
