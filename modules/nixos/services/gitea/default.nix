# Gitea app behind OIDC. Service-account SSH keys go through the admin API with a token the configure mints.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  app = config.selfhost.apps.gitea;
  serviceCfg = config.selfhost.services.gitea;
  oidcCfg = config.selfhost.auth.oidc;

  enabledUsers = lib.filterAttrs (_: u: u.services.gitea.enable) config.selfhost.users;
  serviceAccounts = lib.filterAttrs (_: a: a.services.gitea.enable) config.selfhost.serviceAccounts;

  userListFile = pkgs.writeText "gitea-users.json" (
    builtins.toJSON (
      (lib.mapAttrsToList (_: u: {
        inherit (u)
          username
          email
          firstName
          lastName
          ;
        bot = false;
        sshKeys = [ ];
      }) enabledUsers)
      ++ (lib.mapAttrsToList (name: a: {
        username = name;
        email = "${name}@service.localhost";
        firstName = name;
        lastName = "Service";
        bot = true;
        sshKeys = map (k: { inherit (k) key readOnly; }) a.services.gitea.sshKeys;
      }) serviceAccounts)
    )
  );

  gitea-configure = pkgs.writers.writeNuBin "gitea-configure" {
    makeWrapperArgs = [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [ config.services.gitea.package ])
    ];
  } ./configure.nu;

  # Provisions only the OIDC auth source; runs in gitea's preStart (see below).
  gitea-oidc-source = pkgs.writers.writeNuBin "gitea-oidc-source" {
    makeWrapperArgs = [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath [ config.services.gitea.package ])
    ];
  } ./oidc-source.nu;
in
{
  imports = [
    ./user.nix
    ./service-account.nix
  ];

  options.selfhost = {
    apps.gitea.enable = lib.mkEnableOption "the first-party Gitea app (git server with OIDC login)";

    apps.gitea.ssh = {
      enable = lib.mkEnableOption "Gitea's built-in SSH server for git-over-SSH (off by default: exposes a TCP port; HTTPS git works without it)";
      port = lib.mkOption {
        type = lib.types.port;
        default = 2222;
        description = "Listen port for the built-in SSH server.";
      };
      openFirewall = lib.mkEnableOption "opening the SSH port in the firewall (all interfaces); leave off to scope it yourself";
    };
  };

  config = lib.mkIf app.enable {
    selfhost = {
      services.gitea = {
        displayName = lib.mkDefault "Gitea";
        meta.homepage = lib.mkDefault "https://about.gitea.com";
        meta.description = lib.mkDefault "Git Server";
        meta.category = lib.mkDefault "productivity";
        port = lib.mkDefault 3100;
        subdomain = lib.mkDefault "git";
        access.allowedGroups = lib.mkIf oidcCfg.active (lib.mkDefault [ config.selfhost.groups.admin ]);
        # Gitea keeps a break-glass local admin, so it federates only where a provider exists.
        access.model = lib.mkDefault (if oidcCfg.active then "oidc" else "native");
        # No PKCE: goth's OIDC provider, which Gitea signs in through, sends no code challenge.
        access.oidc = {
          callbackURLs = [ "${serviceCfg.publicUrl}/user/oauth2/${oidcCfg.provider.internalName}/callback" ];
          systemd.dependentServices = [
            "gitea"
            "gitea-configure"
          ];
        };
        healthcheck.path = "/api/healthz";

        backup = {
          package = pkgs.writeShellApplication {
            name = "backup-gitea";
            runtimeInputs = [ pkgs.sqlite ];
            # Repositories, and the database that holds everything else: issues, accounts, keys, settings.
            # `.backup` takes a consistent copy while gitea runs.
            text = ''
              cp -a "${config.services.gitea.repositoryRoot}/." "$OUTPUT_DIR/"
              sqlite3 "${config.services.gitea.database.path}" ".backup '$OUTPUT_DIR/gitea.db'"
            '';
          };
          after = [ "gitea.service" ];
        };
      };

      internal.listeningPorts = lib.optional app.ssh.enable {
        name = "gitea/ssh";
        host = "0.0.0.0";
        port = app.ssh.port;
      };

      # Break-glass admin, reconciled each configure run, so regenerating a lost file is safe.
      runtimeSecrets.gitea-admin-password = {
        owner = "gitea";
        restartUnits = [ "gitea-configure.service" ];
      };
    };

    services.gitea = {
      enable = true;
      settings = {
        server = {
          HTTP_ADDR = "127.0.0.1";
          HTTP_PORT = serviceCfg.port;
          ROOT_URL = serviceCfg.publicUrl;
        }
        // lib.optionalAttrs app.ssh.enable {
          START_SSH_SERVER = true;
          SSH_LISTEN_HOST = "0.0.0.0";
          SSH_LISTEN_PORT = app.ssh.port;
          SSH_PORT = app.ssh.port;
          # The built-in server never reads it; written, it lets each user key into the host's sshd as gitea.
          SSH_CREATE_AUTHORIZED_KEYS_FILE = false;
        };
        service = {
          DISABLE_REGISTRATION = true;
          ENABLE_NOTIFY_MAIL = lib.mkDefault false;
          ENABLE_BASIC_AUTHENTICATION = false;
        };
        session = {
          PROVIDER = lib.mkDefault "file";
          COOKIE_SECURE = true;
        };
        oauth2.ENABLED = false; # Gitea is an OIDC client, not a provider.
        oauth2_client = {
          ENABLE_AUTO_REGISTRATION = true;
          USERNAME = "nickname";
          ACCOUNT_LINKING = "auto";
          UPDATE_AVATAR = true;
        };
        openid = {
          ENABLE_OPENID_SIGNIN = false;
          ENABLE_OPENID_SIGNUP = false;
        };
        # Taste and features, left to the consumer.
        repository = {
          DEFAULT_PRIVATE = lib.mkDefault "private";
          ENABLE_PUSH_CREATE_USER = lib.mkDefault true;
        };
        ui.DEFAULT_THEME = lib.mkDefault "gitea-dark";
        mailer.ENABLED = lib.mkDefault false;
        packages.ENABLED = lib.mkDefault false;
        "cron.update_checker".ENABLED = lib.mkDefault false;
        indexer.REPO_INDEXER_ENABLED = lib.mkDefault false;
        other.SHOW_FOOTER_VERSION = lib.mkDefault false;
        actions.ENABLED = lib.mkDefault false;
      };
    };

    networking.firewall.allowedTCPPorts = lib.mkIf (app.ssh.enable && app.ssh.openFirewall) [ app.ssh.port ];

    # Non-fatal, like gitea itself: an unreachable source on first boot is provisioned on the next start.
    systemd.services.gitea = lib.mkIf (serviceCfg.access.model == "oidc") {
      serviceConfig.SupplementaryGroups = serviceCfg.access.oidc.systemd.supplementaryGroups;
      environment = {
        OIDC_PROVIDER_NAME = oidcCfg.provider.internalName;
        OIDC_DISCOVERY_URL = oidcCfg.provider.discoveryUrl;
        OIDC_CLIENT_ID_FILE = serviceCfg.access.oidc.id.file;
        OIDC_CLIENT_SECRET_FILE = serviceCfg.access.oidc.secret.file;
        OIDC_ADMIN_GROUP = config.selfhost.groups.admin;
      };
      preStart = lib.mkAfter ''
        ${lib.getExe gitea-oidc-source} || echo "gitea-oidc-source: OIDC provider unreachable; starting without the source (will retry next start)"
      '';
    };

    system.checks = [
      (pkgs.runCommand "gitea-api-contract" { } ''
        ${lib.getExe pkgs.selfhost.api-contract-check} ${config.services.gitea.package.src}/templates/swagger/v1-openapi3.generated.json ${./api-contract.json}
        touch $out
      '')
    ];

    systemd.services.gitea-configure = {
      description = "Gitea setup (admin, users, service-account keys)";
      # A switch only restarts running units, so a stopped reconcile would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [ "gitea.service" ];
      requires = [ "gitea.service" ];
      partOf = [ "gitea.service" ];
      restartTriggers = [
        userListFile
        gitea-configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = 600;
        Restart = "on-failure";
        RestartSec = 10;
        User = config.services.gitea.user;
        Group = config.services.gitea.group;
        WorkingDirectory = config.services.gitea.stateDir;
        SupplementaryGroups = lib.optionals (
          serviceCfg.access.model == "oidc"
        ) serviceCfg.access.oidc.systemd.supplementaryGroups;
        # No filesystem sandbox: the gitea CLI writes the DB and app.ini under upstream's stateDir.
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
      };
      environment = {
        GITEA_URL = serviceCfg.url;
        GITEA_ADMIN_PASSWORD_FILE = config.selfhost.runtimeSecrets.gitea-admin-password.path;
        GITEA_CONFIG = "${config.services.gitea.stateDir}/custom/conf/app.ini";
        GITEA_USERS_FILE = userListFile;
      };
      path = [ config.services.gitea.package ];
      script = lib.getExe gitea-configure;
    };
  };
}
