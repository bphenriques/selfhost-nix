# Deliberate OIDC client-secret rotation: an oidc-rotate CLI (always) and an opt-in timer.
{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost.auth.oidc.rotation;
  oidcCfg = config.selfhost.auth.oidc;
  prefix = oidcCfg.systemd.clientProvisionUnitPrefix; # provider-agnostic unit name, set by the provider
  clientNames = lib.attrNames oidcCfg.clients;
  hasRotation = options.selfhost.auth.oidc.systemd.clientProvisionUnitPrefix.isDefined && clientNames != [ ];
  consumerCases = lib.concatStrings (
    lib.mapAttrsToList (
      name: client: "          ${lib.escapeShellArg name}) echo ${lib.escapeShellArgs client.systemd.dependentServices} ;;\n"
    ) oidcCfg.clients
  );

  oidc-rotate = pkgs.writeShellApplication {
    name = "oidc-rotate";
    runtimeInputs = [
      pkgs.systemd
      pkgs.coreutils
    ];
    text = ''
            # Each client's consumers, from config: they only want their provisioning, so systemd lists no RequiredBy.
            consumers_of() {
              case "$1" in
      ${consumerCases}        esac
            }

            # oidc-rotate [<client>]: rotate one client, or all when no argument is given.
            rotate_one() {
              local c="$1"
              echo "Rotating OIDC client secret: $c"
              touch "${oidcCfg.credentials.dir}/$c/rotate"   # the provisioner mints a new secret, then removes it
              # Mint alone, so a failure leaves the consumers running; only then restart them onto the new secret.
              systemctl restart --job-mode=ignore-dependencies "${prefix}$c.service"
              read -ra consumers <<<"$(consumers_of "$c")"
              if [ "''${#consumers[@]}" -gt 0 ]; then systemctl try-restart "''${consumers[@]}"; fi
            }
            if [ "$#" -eq 0 ]; then
              # shellcheck disable=SC2043  # the client list is generated and may have one or many entries
              for c in ${lib.escapeShellArgs clientNames}; do rotate_one "$c"; done
            else
              rotate_one "$1"
            fi
    '';
  };
in
{
  options.selfhost.auth.oidc.rotation = {
    enable = lib.mkEnableOption "a timer that rotates all OIDC client secrets on a schedule";

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "Sun *-*-* 03:00:00";
      example = "monthly";
      description = "systemd OnCalendar expression for the rotation timer (default: weekly, Sunday 03:00).";
    };

  };

  config = lib.mkMerge [
    # On-demand rotation is always available wherever there are clients to rotate.
    (lib.mkIf hasRotation {
      environment.systemPackages = [ oidc-rotate ];
    })

    (lib.mkIf (cfg.enable && hasRotation) {
      systemd.services.oidc-rotate = {
        description = "Rotate OIDC client secrets";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe oidc-rotate;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          ProtectKernelTunables = true;
          ProtectControlGroups = true;
          RestrictSUIDSGID = true;
          ReadWritePaths = [ oidcCfg.credentials.dir ]; # writes the rotate marker
        };
      };

      systemd.timers.oidc-rotate = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.schedule;
          Persistent = true;
          RandomizedDelaySec = "30m";
        };
      };

      # A failed rotation leaves clients holding secrets the provider rejects, so name a topic for it.
      selfhost.tasks.oidc-rotate.systemdServices = [ "oidc-rotate" ];
    })
  ];
}
