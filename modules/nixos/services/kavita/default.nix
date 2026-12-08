# First-party Kavita app on nixpkgs' `services.kavita`: libraries and OIDC accounts reconciled by configure.nu.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.kavita;
  serviceCfg = cfg.services.kavita;
  oidcCfg = cfg.auth.oidc;
  kavitaCfg = config.services.kavita;
  federated = serviceCfg.access.model == "oidc";

  contract = lib.importJSON ./api-contract.json;
  inherit (contract) enums;

  people = lib.filter (u: !u.isAdmin) (lib.attrValues cfg.users);
  limited = lib.filter (u: u.services.kavita.ageRating != "NotApplicable") people;

  configFile = pkgs.writeText "kavita-config.json" (
    builtins.toJSON {
      hostName = serviceCfg.publicUrl;
      libraries = map (l: {
        inherit (l) name folders;
        type = enums.LibraryType.${l.type};
        fileGroupTypes = map (t: enums.FileTypeGroup.${t}) l.fileTypes;
      }) app.libraries;
      oidc =
        if federated then
          {
            providerName = "Login with ${oidcCfg.provider.displayName}";
            inherit (app) defaultRoles;
            # A new account, or one with no framework user, fails closed: as strict as the strictest declared user.
            newAccount = {
              ageRating =
                if limited == [ ] then
                  enums.AgeRating.NotApplicable
                else
                  lib.foldl' lib.min 99 (map (u: enums.AgeRating.${u.services.kavita.ageRating}) limited);
              includeUnrated = limited == [ ];
              libraries = if lib.any (u: u.services.kavita.libraries != null) people then [ ] else null;
            };
            identityProvider = enums.IdentityProvider.OpenIdConnect;
            admins = map (u: u.username) (lib.filter (u: u.isAdmin) (lib.attrValues cfg.users));
            users = lib.listToAttrs (
              map (
                u:
                lib.nameValuePair u.username {
                  ageRating = enums.AgeRating.${u.services.kavita.ageRating};
                  inherit (u.services.kavita) includeUnrated libraries;
                }
              ) (lib.attrValues cfg.users)
            );
          }
        else
          null;
    }
  );

  kavita-configure = pkgs.writers.writeNuBin "kavita-configure" ./configure.nu;
in
{
  imports = [ ./user.nix ];

  options.selfhost.apps.kavita = {
    enable = lib.mkEnableOption "the first-party Kavita app (comics, manga and books)";

    libraries = lib.mkOption {
      default = [ ];
      description = "Libraries to ensure, by name. Folders, type and file types are reconciled, and the rest stays as set in Kavita.";
      example = lib.literalExpression ''
        [ { name = "Books"; type = "Book"; folders = [ "/srv/media/books" ]; fileTypes = [ "Epub" "Pdf" ]; } ]
      '';
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              description = "Library name, its identity: renaming one creates another.";
            };
            type = lib.mkOption {
              type = lib.types.enum (lib.attrNames enums.LibraryType);
              description = "Kavita library type.";
            };
            folders = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "Folders scanned into the library, mounted read-only for Kavita.";
            };
            fileTypes = lib.mkOption {
              type = lib.types.listOf (lib.types.enum (lib.attrNames enums.FileTypeGroup));
              description = "File types the scanner picks up.";
            };
          };
        }
      );
    };

    defaultRoles = lib.mkOption {
      type = lib.types.listOf (
        lib.types.enum [
          "Login"
          "Download"
          "Bookmark"
          "Change Password"
          "Change Restriction"
          "Read Only"
          "Promote"
        ]
      );
      default = [
        "Login"
        "Download"
        "Bookmark"
      ];
      description = "Kavita roles of every OIDC account. Admin group members get Admin instead.";
    };
  };

  config = lib.mkIf app.enable {
    assertions = lib.mapAttrsToList (
      name: u:
      let
        unknown = lib.subtractLists (map (l: l.name) app.libraries) u.services.kavita.libraries;
      in
      {
        assertion = unknown == [ ];
        message = "selfhost.users.${name}.services.kavita.libraries names undeclared libraries: ${toString unknown}";
      }
    ) (lib.filterAttrs (_: u: u.services.kavita.libraries != null) cfg.users);

    selfhost = {
      services.kavita = {
        displayName = lib.mkDefault "Kavita";
        meta.homepage = lib.mkDefault "https://www.kavitareader.com";
        meta.description = lib.mkDefault "Comics, Manga and Books";
        meta.category = lib.mkDefault "media";
        port = lib.mkDefault 5000;
        # Kavita keeps its own login either way, so it federates only where a provider exists.
        access.model = lib.mkDefault (if oidcCfg.active then "oidc" else "native");
        access.allowedGroups = lib.mkIf oidcCfg.active (lib.mkDefault [ cfg.groups.admin ]);
        access.oidc = {
          pkce = true;
          callbackURLs = lib.mkDefault [
            "${serviceCfg.publicUrl}/signin-oidc"
            "${serviceCfg.publicUrl}/signout-callback-oidc"
          ];
          systemd.dependentServices = [ "kavita" ];
        };
        healthcheck.path = "/api/health";
        storage.users = [ kavitaCfg.user ];
        # Reading progress and per-user state, which a rescan does not rebuild.
        backup.package = pkgs.writeShellApplication {
          name = "backup-kavita";
          runtimeInputs = [ pkgs.sqlite ];
          text = ''sqlite3 "${kavitaCfg.dataDir}/config/kavita.db" ".backup '$OUTPUT_DIR/kavita.db'"'';
        };
      };

      runtimeSecrets = {
        kavita-token-key = {
          bytes = 64;
          restartUnits = [ "kavita.service" ];
        };
        # The account the reconcile signs in as; people sign in through the provider.
        kavita-admin-password = {
          onMissing.generateOnce = "${kavitaCfg.dataDir}/config/kavita.db";
          restartUnits = [
            "kavita.service"
            "kavita-configure.service"
          ];
        };
      };
    };

    services.kavita = {
      enable = true;
      credentials = {
        token_key = cfg.runtimeSecrets.kavita-token-key.path;
      }
      // lib.optionalAttrs federated {
        oidc_id = serviceCfg.access.oidc.id.file;
        oidc_secret = serviceCfg.access.oidc.secret.file;
      };
      settings = {
        Port = serviceCfg.port;
        IpAddresses = serviceCfg.host;
      }
      // lib.optionalAttrs federated {
        OpenIdConnectSettings = {
          Authority = oidcCfg.provider.issuerUrl;
          ClientId = "@oidc_id@";
          Secret = "@oidc_secret@";
        };
      };
    };

    systemd.services.kavita.serviceConfig.ReadOnlyPaths = lib.concatMap (l: l.folders) app.libraries;

    system.checks = [
      (pkgs.runCommand "kavita-api-contract" { } ''
        ${lib.getExe pkgs.selfhost.api-contract-check} ${kavitaCfg.package.src}/openapi.json ${./api-contract.json}
        touch $out
      '')
    ];

    systemd.services.kavita-configure = {
      description = "Reconcile Kavita libraries, settings and OIDC accounts";
      # A switch only restarts running units, so a stopped reconcile would never pick up its fix.
      wantedBy = [ "multi-user.target" ];
      after = [ "kavita.service" ];
      requires = [ "kavita.service" ];
      partOf = [ "kavita.service" ];
      restartTriggers = [
        configFile
        kavita-configure
      ];
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      environment = {
        KAVITA_URL = serviceCfg.url;
        KAVITA_CONFIG_FILE = configFile;
        KAVITA_ADMIN_PASSWORD_FILE = "%d/admin-password";
      };
      serviceConfig = {
        Type = "oneshot";
        DynamicUser = true;
        LoadCredential = [ "admin-password:${cfg.runtimeSecrets.kavita-admin-password.path}" ];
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
      script = lib.getExe kavita-configure;
    };
  };
}
