# First-party Papra app: document management on nixpkgs' `services.papra`, federated when a provider exists.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost;
  app = cfg.apps.papra;
  serviceCfg = cfg.services.papra;
  oidcCfg = cfg.auth.oidc;
  papraCfg = config.services.papra;
  federated = serviceCfg.access.model == "oidc";
in
{
  options.selfhost.apps.papra = {
    enable = lib.mkEnableOption "the first-party Papra app (document management)";
    ocrLanguages = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "eng"
        "por"
      ];
      description = "Tesseract language codes to OCR with; empty leaves OCR to Papra's defaults.";
    };
  };

  config = lib.mkIf app.enable {
    selfhost = {
      services.papra = {
        displayName = lib.mkDefault "Papra";
        meta.homepage = lib.mkDefault "https://papra.app";
        meta.description = lib.mkDefault "Document Management";
        meta.category = lib.mkDefault "productivity";
        port = lib.mkDefault 1221;
        access.allowedGroups = lib.mkIf oidcCfg.active (lib.mkDefault [ cfg.groups.admin ]);
        # Papra's own email login is the consumer's to configure; it federates only where a provider exists.
        access.model = lib.mkDefault (if oidcCfg.active then "oidc" else "native");
        access.oidc = {
          pkce = true;
          callbackURLs = lib.mkDefault [ "${serviceCfg.publicUrl}/api/auth/oauth2/callback/${oidcCfg.provider.internalName}" ];
          systemd.dependentServices = [ "papra" ];
        };
        healthcheck.path = "/api/health"; # 500 while the database is unhealthy
        storage.users = [ papraCfg.user ];
      };

      runtimeSecrets.papra-auth-secret = {
        bytes = 48;
        restartUnits = [ "papra.service" ];
      };
      runtimeTemplates."papra.env" = {
        content = ''
          AUTH_SECRET=${cfg.runtimePlaceholder.papra-auth-secret}
        ''
        + lib.optionalString federated ''
          AUTH_PROVIDERS_CUSTOMS=[{"providerId":"${oidcCfg.provider.internalName}","providerName":"${oidcCfg.provider.displayName}","type":"oidc","discoveryUrl":"${oidcCfg.provider.issuerUrl}/.well-known/openid-configuration","clientId":"${cfg.oidcPlaceholder.papra.id}","clientSecret":"${cfg.oidcPlaceholder.papra.secret}","scopes":["openid","profile","email"],"pkce":true}]
        '';
        restartUnits = [ "papra.service" ];
      };
    };

    services.papra = {
      enable = true;
      environmentFiles = [ cfg.runtimeTemplates."papra.env".path ];
      environment = {
        APP_BASE_URL = lib.mkDefault serviceCfg.publicUrl;
        PORT = lib.mkDefault serviceCfg.port;
        SERVER_HOSTNAME = lib.mkDefault serviceCfg.host;
      }
      // lib.optionalAttrs (app.ocrLanguages != [ ]) {
        DOCUMENTS_OCR_LANGUAGES = lib.concatStringsSep "," app.ocrLanguages;
      }
      // lib.optionalAttrs federated {
        # Registration stays on: Papra applies it to OIDC sign-up too, and the provider's group check is the gate.
        AUTH_PROVIDERS_EMAIL_IS_ENABLED = lib.mkDefault false;
      };
    };

    # Papra prefers a tesseract binary over tesseract.js, which fetches language data on every start.
    systemd.services.papra.path = lib.mkIf (app.ocrLanguages != [ ]) [
      (pkgs.tesseract.override { enableLanguages = app.ocrLanguages; })
    ];
  };
}
