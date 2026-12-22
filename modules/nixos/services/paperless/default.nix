# First-party Paperless-ngx app on nixpkgs' `services.paperless`. Service accounts are provisioned by configure.nu.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.paperless;
  serviceCfg = cfg.services.paperless;
  oidcCfg = cfg.auth.oidc;
  paperlessCfg = config.services.paperless;
  federated = serviceCfg.access.model == "oidc";

  shareMounts = map (m: cfg.storage.mounts.smb.shares.${m}.localMount) serviceCfg.storage.mounts;
  onShare = path: lib.any (mount: lib.hasPrefix "${mount}/" "${path}/") shareMounts;
  paths = with paperlessCfg; [
    dataDir
    mediaDir
    consumptionDir
  ];
  sharedPaths = lib.filter onShare paths;

  units = [
    "paperless-scheduler"
    "paperless-task-queue"
    "paperless-consumer"
    "paperless-web"
  ];
  # Upstream's key generator reads the same environment file before any of them starts.
  envUnits = [ "paperless-secret-key" ] ++ units;

  serviceAccounts = lib.filterAttrs (_: a: a.services.paperless.enable) cfg.serviceAccounts;
  defaultPasswordFile = name: "${cfg.runtimeSecretsDir}/paperless-password-${name}";
  adminUsername = "homelab-admin";

  paperless-configure = pkgs.writers.writeNuBin "paperless-configure" ./configure.nu;
in
{
  imports = [ ./service-account.nix ];

  options.selfhost.apps.paperless.enable = lib.mkEnableOption "the first-party Paperless-ngx app (document management)";

  config = lib.mkIf app.enable {
    selfhost = {
      services.paperless = {
        displayName = lib.mkDefault "Paperless";
        meta.homepage = lib.mkDefault "https://docs.paperless-ngx.com";
        meta.description = lib.mkDefault "Document Management";
        meta.category = lib.mkDefault "productivity";
        port = lib.mkDefault 28981;
        systemdServices = units;
        access.allowedGroups = lib.mkIf oidcCfg.active (lib.mkDefault [ cfg.groups.admin ]);
        # Paperless keeps its own login either way, so it federates only where a provider exists.
        access.model = lib.mkDefault (if oidcCfg.active then "oidc" else "native");
        access.oidc = {
          pkce = true;
          callbackURLs = lib.mkDefault [
            "${serviceCfg.publicUrl}/accounts/oidc/${oidcCfg.provider.internalName}/login/callback/"
            "x-paperless://oidc-callback" # where an iOS app that signs in itself returns, as its error named
          ];
          systemd.dependentServices = envUnits;
        };
        # Every API route needs a login; the sign-in page answers 200 without one.
        healthcheck.path = "/accounts/login/";
        storage.users = [ paperlessCfg.user ];
        backup.package = lib.mkIf paperlessCfg.exporter.enable (
          lib.mkDefault (
            pkgs.writeShellApplication {
              name = "backup-paperless";
              runtimeInputs = [
                config.systemd.package
                pkgs.coreutils
              ];
              text = ''
                systemctl start --wait paperless-exporter.service   # Type=simple upstream: a plain start returns at once
                cp -a ${paperlessCfg.exporter.directory}/. "$OUTPUT_DIR/"
              '';
            }
          )
        );
      };

      internal.listeningPorts = lib.optionals paperlessCfg.configureTika [
        {
          name = "paperless/tika";
          host = config.services.tika.listenAddress;
          inherit (config.services.tika) port;
        }
        {
          name = "paperless/gotenberg";
          host = config.services.gotenberg.bindIP;
          inherit (config.services.gotenberg) port;
        }
      ];

      runtimeSecrets = {
        # Upstream creates the superuser from it on first start; people sign in through the provider.
        paperless-admin-password.restartUnits = [
          "paperless-scheduler.service"
          "paperless-configure.service"
        ];
      }
      // lib.mapAttrs' (
        name: _:
        lib.nameValuePair "paperless-password-${name}" {
          bytes = 32; # only ever copied into the client's own secrets
          restartUnits = [ "paperless-configure.service" ];
        }
      ) (lib.filterAttrs (name: a: a.services.paperless.passwordFile == defaultPasswordFile name) serviceAccounts);

      # Sourced by bash and read by systemd, so the JSON is single-quoted for both.
      runtimeTemplates."paperless.env" = lib.mkIf federated {
        content = ''
          PAPERLESS_SOCIALACCOUNT_PROVIDERS='${
            builtins.toJSON {
              openid_connect = {
                SCOPE = [
                  "openid"
                  "profile"
                  "email"
                  "groups"
                ];
                OAUTH_PKCE_ENABLED = true;
                APPS = [
                  {
                    provider_id = oidcCfg.provider.internalName;
                    name = oidcCfg.provider.displayName;
                    client_id = cfg.oidcPlaceholder.paperless.id;
                    secret = cfg.oidcPlaceholder.paperless.secret;
                    settings.server_url = oidcCfg.provider.issuerUrl;
                  }
                ];
              };
            }
          }'
        '';
        owner = paperlessCfg.user;
        restartUnits = map (u: "${u}.service") envUnits;
      };
    };

    services.paperless = {
      enable = true;
      address = serviceCfg.host;
      inherit (serviceCfg) port;
      passwordFile = cfg.runtimeSecrets.paperless-admin-password.path;
      environmentFile = lib.mkIf federated cfg.runtimeTemplates."paperless.env".path;
      settings = {
        PAPERLESS_ADMIN_USER = adminUsername;
        PAPERLESS_URL = lib.mkDefault serviceCfg.publicUrl;
        # PAPERLESS_URL narrows allowed hosts to its own, which would refuse the health probe.
        PAPERLESS_ALLOWED_HOSTS = lib.mkDefault serviceCfg.host;
      }
      // lib.optionalAttrs federated {
        PAPERLESS_APPS = "allauth.socialaccount.providers.openid_connect";
        PAPERLESS_SOCIAL_AUTO_SIGNUP = true;
        PAPERLESS_DISABLE_REGULAR_LOGIN = lib.mkDefault true;
        PAPERLESS_REDIRECT_LOGIN_TO_SSO = lib.mkDefault true;
        PAPERLESS_SOCIAL_ACCOUNT_SYNC_SUPERUSER_GROUP = cfg.groups.admin;
      };
    };

    systemd.services.tika = lib.mkIf paperlessCfg.configureTika {
      serviceConfig.SuccessExitStatus = "143"; # a JVM's exit on SIGTERM
    };

    # Upstream requires the mount of every writable path, which on a share would bypass the automount guard.
    systemd.services.paperless-scheduler.unitConfig.RequiresMountsFor = lib.mkIf (sharedPaths != [ ]) (
      lib.mkForce (lib.subtractLists sharedPaths paths)
    );
    systemd.services.paperless-secret-key.unitConfig.RequiresMountsFor = lib.mkIf (onShare paperlessCfg.dataDir) (
      lib.mkForce [ ]
    );
    # tmpfiles at boot would trigger the automount before the network is up.
    systemd.tmpfiles.settings."10-paperless" = lib.genAttrs (
      sharedPaths ++ lib.optional (onShare paperlessCfg.dataDir) "${paperlessCfg.dataDir}/index"
    ) (_: lib.mkForce { });

    # Runs with no accounts too, so the last one removed is retired.
    systemd.services.paperless-configure = {
      description = "Provision Paperless service accounts";
      # A switch only restarts running units, so a stopped reconcile would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [ "paperless-web.service" ];
      requires = [ "paperless-web.service" ];
      partOf = [ "paperless-web.service" ];
      restartTriggers = [ paperless-configure ];
      environment = {
        PAPERLESS_URL = serviceCfg.url;
        PAPERLESS_ADMIN_USERNAME = adminUsername;
        SERVICE_ACCOUNTS = toString (lib.attrNames serviceAccounts);
      };
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        RemainAfterExit = true;
        LoadCredential = [
          "admin-password:${cfg.runtimeSecrets.paperless-admin-password.path}"
        ]
        ++ lib.mapAttrsToList (name: a: "password-${name}:${a.services.paperless.passwordFile}") serviceAccounts;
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
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      script = lib.getExe paperless-configure;
    };
  };
}
