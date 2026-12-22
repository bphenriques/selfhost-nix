{
  lib,
  config,
  options,
  ...
}:
let
  selfhostCfg = config.selfhost;
  cfg = selfhostCfg.auth.oidc;
  # Persistent, since nothing re-derives them: a tmpfs would regenerate them every boot.
  credentialsBaseDir = "/var/lib/homelab-oidc";

  oidcServices = lib.filterAttrs (_: svc: svc.access.model == "oidc") selfhostCfg.services;

  derivedClients = lib.mapAttrs (_: svc: svc.access.oidc // { inherit (svc.access) allowedGroups; }) oidcServices;

  enabledUsers = lib.filterAttrs (_: u: u.auth.oidc.enable) selfhostCfg.users;
in
{
  options.selfhost.auth.oidc = {
    active = lib.mkOption {
      type = lib.types.bool;
      readOnly = true;
      default = options.selfhost.auth.oidc.provider.issuerUrl.isDefined;
      defaultText = lib.literalMD "true once a provider defines `provider.issuerUrl`";
      description = "Whether an OIDC provider is active. Compose service defaults against this.";
    };

    provider = {
      displayName = lib.mkOption {
        type = lib.types.str;
        description = "Display name of the OIDC provider (shown in UI)";
      };

      internalName = lib.mkOption {
        type = lib.types.str;
        description = "Internal name for URLs and identifiers";
      };

      issuerUrl = lib.mkOption {
        type = lib.types.str;
        description = "OIDC issuer URL (e.g. https://auth.example.com). Left undefined until a provider sets it, which is what `active` reads.";
      };

      signingAlgorithm = lib.mkOption {
        type = lib.types.str;
        example = "ES384";
        description = "JWS algorithm of the provider's ID-token key, for clients that pin it rather than read discovery (Immich). Must match the key.";
      };

      discoveryUrl = lib.mkOption {
        type = lib.types.str;
        default = "${cfg.provider.issuerUrl}/.well-known/openid-configuration";
        defaultText = lib.literalMD "`<issuerUrl>/.well-known/openid-configuration`";
        readOnly = true;
        description = "OIDC discovery document URL (derived from issuerUrl); for consumers that need the full well-known URL rather than the bare issuer.";
      };
    };

    credentials = {
      dir = lib.mkOption {
        type = lib.types.str;
        default = credentialsBaseDir;
        readOnly = true;
        description = "Base directory holding each client's id and secret. Persistent, not tmpfs: these have no source to re-derive from, so a tmpfs would mint new ones every boot.";
      };
    };

    clients = lib.mkOption {
      # Raw passthrough of the typed schemas/oidc.nix submodule, so the fields are declared once.
      type = lib.types.attrsOf lib.types.raw;
      default = derivedClients;
      defaultText = lib.literalMD "each `services.<name>.access.oidc` whose `access.model` is `oidc`, plus its `allowedGroups`";
      readOnly = true;
      description = "Derived OIDC client configs keyed by service name (read-only)";
    };

    systemd.clientProvisionUnitPrefix = lib.mkOption {
      type = lib.types.str;
      description = "Prefix for per-client provisioning unit names (provider sets this; e.g. '<provider>-provision-client-' yields '<provider>-provision-client-<name>.service').";
    };
  };

  config = lib.mkIf (derivedClients != { }) (
    let
      allDependentServices = lib.concatLists (
        lib.mapAttrsToList (_: client: client.systemd.dependentServices) derivedClients
      );
      hasProvisionUnits = options.selfhost.auth.oidc.systemd.clientProvisionUnitPrefix.isDefined;
      invitedUsers = lib.attrNames (lib.filterAttrs (_: u: u.auth.oidc.inviteByEmail) enabledUsers);
      # Only OIDC users need a dotted domain, so placeholders like `guest@localhost` stay legal elsewhere.
      badEmails = lib.attrNames (
        lib.filterAttrs (_: u: builtins.match "[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+" u.email == null) enabledUsers
      );
    in
    {
      assertions = [
        {
          assertion = badEmails == [ ];
          message = "OIDC users whose email the provider will reject, because the domain has no dot: ${toString badEmails}. A create failure aborts provisioning for every other user in the same run, so this is caught here. Use a reserved placeholder domain such as local.invalid.";
        }
        {
          assertion = invitedUsers == [ ] || selfhostCfg.mail.active;
          message = "Users ask for an emailed OIDC enrolment link but selfhost.mail is unset: ${toString invitedUsers}. Configure selfhost.mail, or leave auth.oidc.inviteByEmail off and mint the link with `pocket-id one-time-access-token <user>`.";
        }
        {
          assertion = hasProvisionUnits || allDependentServices == [ ];
          message = "selfhost.auth.oidc.systemd.clientProvisionUnitPrefix must be set when OIDC clients have dependentServices configured. Without it, systemd ordering is silently skipped.";
        }
      ];

      users.groups = lib.mapAttrs' (_: client: lib.nameValuePair client.group { }) derivedClients;

      systemd.services = lib.mkIf hasProvisionUnits (
        lib.mkMerge (
          lib.mapAttrsToList (
            name: client:
            let
              clientProvisionUnit = "${cfg.systemd.clientProvisionUnitPrefix}${name}.service";
            in
            lib.listToAttrs (
              map (svcName: {
                name = svcName;
                value = {
                  requires = [ clientProvisionUnit ];
                  after = [ clientProvisionUnit ];
                  partOf = [ clientProvisionUnit ];
                };
              }) client.systemd.dependentServices
            )
          ) derivedClients
        )
      );
    }
  );
}
