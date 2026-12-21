{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.selfhost.backup;
  selfhostCfg = config.selfhost;

  stateDir = "/var/lib/homelab-backup";
  targetRoot = name: "${stateDir}/${name}";
  targetSrc = name: "${targetRoot name}/src";
  targetExtras = name: "${targetSrc name}/extras";
  scopeTag = name: "target:${name}";

  # NAS, sync and OS metadata, always excluded; snapshot views would otherwise be walked once per snapshot.
  metadataGlobs = [
    "!@eaDir"
    "!.stfolder"
    "!.stversions"
    "!.Trash*"
    "!@Recycle"
    "!$RECYCLE.BIN"
    "!.DS_Store"
    "!Thumbs.db"
    "!#snapshot"
    "!#recycle"
    "!.zfs"
  ];

  notifyCfg = config.selfhost.notify;
  backupTaskCfg = config.selfhost.tasks.backup;

  rusticManage = "${cfg.package}/bin/rustic-manage-bin";
  rusticManageEnv = {
    STATE_DIR = stateDir;
    SEND_NOTIFICATION = "${notifyCfg.package}/bin/send-notification";
    BACKUP_HOST = config.networking.hostName;
    # ProtectHome hides root's default cache, and without one every run re-reads the repository's index.
    RUSTIC_CACHE_DIR = "/var/cache/homelab-backup";
  }
  // lib.optionalAttrs notifyCfg.active {
    NOTIFY_URL = notifyCfg.url;
    NOTIFY_TOPIC = backupTaskCfg.integrations.notify.topic;
    NOTIFY_TOKEN_FILE = backupTaskCfg.integrations.notify.tokenFile;
  };

  tomlFormat = pkgs.formats.toml { };

  servicesWithBackup = lib.filterAttrs (_: svc: svc.backup.enable) selfhostCfg.services;

  activeTargets = lib.filterAttrs (_: t: t.enable) cfg.targets;

  resolveHooks =
    t:
    lib.genAttrs t.services (svcName: {
      inherit (selfhostCfg.services.${svcName}.backup) package after;
    })
    // lib.mapAttrs (_: h: { inherit (h) package after; }) t.hooks;

  mkRusticProfile =
    name: t:
    tomlFormat.generate "rustic-${name}.toml" (
      {
        repository = {
          inherit (t) repository;
          password-file = t.passwordFile;
        };
        backup = {
          exclude-if-present = [ ".nobackup" ];
          git-ignore = true;
          no-require-git = true;
          globs = metadataGlobs ++ t.globs;
          tags = [ (scopeTag name) ];
          snapshots = [ { sources = [ (targetSrc name) ]; } ];
        };
        # Unscoped, `forget` would apply this host's retention to a co-tenant's snapshots. Filters only work under [snapshot-filter].
        snapshot-filter = {
          filter-hosts = [ config.networking.hostName ];
          filter-tags = [ (scopeTag name) ];
        };
        forget = {
          inherit (t) prune;
          # Escape hatch: `rustic tag --add keep-forever <id>` pins a snapshot against any policy.
          keep-tags = [ "keep-forever" ];
          keep-within-daily = t.retention.daily;
          keep-within-weekly = t.retention.weekly;
          keep-within-monthly = t.retention.monthly;
          keep-within-yearly = t.retention.yearly;
        };
        # Backend credentials live in a sops-rendered secrets profile; omit for local (path) repos.
      }
      // lib.optionalAttrs (t.backendCredentialsFile != null) {
        global.use-profiles = [ "${name}-secrets" ];
      }
    );

  mkAssembleScript =
    name: hooks:
    pkgs.writeShellApplication {
      name = "homelab-backup-assemble-${name}";
      runtimeInputs = [ pkgs.coreutils ];
      text = lib.concatStrings (
        lib.mapAttrsToList (hookName: hook: ''
          echo "Hook: ${hookName}"
          rm -rf -- "${targetExtras name}/${hookName}"
          install -d -m 0750 -- "${targetExtras name}/${hookName}"
          OUTPUT_DIR="${targetExtras name}/${hookName}" ${lib.getExe hook.package}
        '') hooks
      );
    };

  # A local repository is written in place, so the sandbox opens it beside the state dir.
  hardenedServiceConfig = t: {
    Type = "oneshot";
    User = "root";
    Group = "root";
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    NoNewPrivileges = true;
    ProtectKernelTunables = true;
    ProtectControlGroups = true;
    RestrictSUIDSGID = true;
    ReadWritePaths = [ stateDir ] ++ lib.optional (lib.hasPrefix "/" t.repository) t.repository;
    CacheDirectory = "homelab-backup";
  };

  mkBackupService =
    name: t:
    let
      hooks = resolveHooks t;
      hookDeps = lib.unique (lib.concatMap (h: h.after) (lib.attrValues hooks));
    in
    lib.nameValuePair "homelab-backup-${name}" {
      description = "Homelab backup: ${name}";
      after = [
        "network-online.target"
        "remote-fs.target"
      ]
      ++ lib.optional (notifyCfg.provisioningUnit != null) notifyCfg.provisioningUnit
      ++ hookDeps;
      wants = [
        "network-online.target"
      ]
      ++ lib.optional (notifyCfg.provisioningUnit != null) notifyCfg.provisioningUnit;
      requires = hookDeps;
      # Hard mount, not the automount guard: BindReadOnlyPaths would capture an untriggered autofs path as empty.
      unitConfig.RequiresMountsFor = lib.attrValues t.bindings ++ lib.optional (lib.hasPrefix "/" t.repository) t.repository;
      environment = rusticManageEnv;
      serviceConfig = hardenedServiceConfig t // {
        # Only when there is something to assemble: an empty hook set would still build a derivation.
        ExecStartPre = lib.optional (hooks != { }) (lib.getExe (mkAssembleScript name hooks));
        ExecStart = "${rusticManage} backup ${name}";
        # Runs on failure too; list form merges with the failure-notify ExecStopPost.
        ExecStopPost = [
          "${pkgs.findutils}/bin/find ${targetExtras name} -mindepth 1 -maxdepth 1 -exec ${pkgs.coreutils}/bin/rm -rf -- {} +"
        ];
        TimeoutStartSec = "6h";
        BindReadOnlyPaths = lib.mapAttrsToList (dst: src: "${src}:${targetSrc name}${dst}") t.bindings;
      };
    };

  mkVerifyService =
    name: t:
    lib.nameValuePair "homelab-backup-${name}-verify" {
      description = "Homelab backup verification: ${name}";
      after = [
        "network-online.target"
        "homelab-backup-${name}.service"
      ]
      ++ lib.optional (notifyCfg.provisioningUnit != null) notifyCfg.provisioningUnit;
      wants = [
        "network-online.target"
      ]
      ++ lib.optional (notifyCfg.provisioningUnit != null) notifyCfg.provisioningUnit;
      unitConfig.RequiresMountsFor = lib.optional (lib.hasPrefix "/" t.repository) t.repository;
      environment = rusticManageEnv;
      serviceConfig = hardenedServiceConfig t // {
        ExecStart = "${rusticManage} verify ${name}";
        TimeoutStartSec = "3h";
      };
    };

  mkTimer =
    name: suffix: schedule:
    lib.nameValuePair "homelab-backup-${name}${suffix}" {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = schedule;
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
    };

  hookModule = lib.types.submodule {
    options = {
      package = lib.mkOption {
        type = lib.types.package;
        description = "Package providing a backup script. OUTPUT_DIR points to a fresh, empty directory for the hook's output.";
      };
      after = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Systemd units this hook must run after (e.g. the service whose data it snapshots).";
      };
    };
  };
in
{
  options.selfhost.backup = {
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.selfhost.rustic-manage;
      defaultText = lib.literalExpression "pkgs.selfhost.rustic-manage";
      description = "The rustic-manage package to use (shared by all targets).";
    };

    targets = lib.mkOption {
      default = { };
      description = "Backup destinations, each an independent rustic pipeline. See the security chapter before sharing a repository.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            enable = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Whether this target runs. Off keeps the configuration but drops the units, for pausing one destination without deleting how it is set up.";
            };
            repository = lib.mkOption {
              type = lib.types.str;
              description = "rustic repository string (e.g. 'opendal:b2').";
            };
            backendCredentialsFile = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Storage backend access credentials as a rustic secrets TOML ([repository.options]); symlinked to /etc/rustic/<name>-secrets.toml. Null for local-path repositories (no backend auth).";
            };
            passwordFile = lib.mkOption {
              type = lib.types.str;
              description = "rustic repository encryption password file.";
            };
            retention = lib.mkOption {
              description = "Snapshot retention policy (rustic forget keep-within-*).";
              type = lib.types.submodule {
                options = {
                  daily = lib.mkOption {
                    type = lib.types.str;
                    description = "How long to keep daily snapshots (rustic keep-within-daily; e.g. 7 days).";
                  };
                  weekly = lib.mkOption {
                    type = lib.types.str;
                    description = "How long to keep weekly snapshots (e.g. 1 month).";
                  };
                  monthly = lib.mkOption {
                    type = lib.types.str;
                    description = "How long to keep monthly snapshots (e.g. 1 year).";
                  };
                  yearly = lib.mkOption {
                    type = lib.types.str;
                    description = "How long to keep yearly snapshots (e.g. 2 years).";
                  };
                };
              };
            };

            globs = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              example = [ "!**/media/downloads" ];
              description = "Extra rustic globs (`!` excludes) on top of the NAS, sync and OS metadata ones; anchor a path with `**/`.";
            };

            bindings = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              example = {
                "/nas/notes" = "/mnt/nas/notes";
              };
              description = "Virtual backup path (key, must start with '/') -> source path (value), mounted read-only into this target's tree.";
            };
            services = lib.mkOption {
              type = lib.types.listOf (lib.types.enum (lib.attrNames servicesWithBackup));
              default = [ ];
              description = "Registry services whose backup hook to run for this target (must declare services.<name>.backup.package).";
            };
            hooks = lib.mkOption {
              type = lib.types.attrsOf hookModule;
              default = { };
              description = "Standalone pre-backup hooks not tied to a registry service (e.g. GitHub), run for this target.";
            };

            prune = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Whether `forget` also prunes. In a repository shared by several hosts, exactly one may.";
            };

            backupSchedule = lib.mkOption {
              type = lib.types.str;
              default = "*-*-* 03:00:00";
              description = "systemd OnCalendar schedule for the backup timer.";
            };
            verifySchedule = lib.mkOption {
              type = lib.types.str;
              default = "Sun *-*-* 05:00:00";
              description = "systemd OnCalendar schedule for the verification timer.";
            };
          };
        }
      );
    };
  };

  config = lib.mkMerge [
    # Still needs a topic when every target is paused, or enabling notify fails on a missing one.
    (lib.mkIf (cfg.targets != { }) {
      # No topic default, so a topic cannot outlive the publisher a default pointed at.
      selfhost.tasks.backup.integrations.notify.titlePrefix = lib.mkDefault config.networking.hostName;
    })
    (lib.mkIf (activeTargets != { }) {
      assertions =
        let
          badBindingKeys = lib.filter (k: !(lib.hasPrefix "/" k) || k == "/extras" || lib.hasPrefix "/extras/" k) (
            lib.concatMap (t: lib.attrNames t.bindings) (lib.attrValues activeTargets)
          );

          nameCollisions = lib.concatLists (
            lib.mapAttrsToList (
              name: t: map (n: "${name}.${n}") (lib.intersectLists t.services (lib.attrNames t.hooks))
            ) activeTargets
          );

          referencedServices = lib.unique (lib.concatMap (t: t.services) (lib.attrValues activeTargets));
          orphanServices = lib.subtractLists referencedServices (lib.attrNames servicesWithBackup);

          # Same-host case only; the fleet-wide form belongs to whatever evaluates every host.
          pruning = lib.filterAttrs (_: t: t.prune) activeTargets;
          doublePruned = lib.attrNames (
            lib.filterAttrs (_: names: lib.length names > 1) (
              lib.groupBy (name: pruning.${name}.repository) (lib.attrNames pruning)
            )
          );
        in
        [
          {
            assertion = badBindingKeys == [ ];
            message = "Backup binding keys must be absolute paths outside the reserved /extras namespace: ${toString badBindingKeys}";
          }
          {
            assertion = nameCollisions == [ ];
            message = "Backup service and standalone hooks share a name (same extras dir): ${toString nameCollisions}";
          }
          {
            assertion = orphanServices == [ ];
            message = "Services declare a backup.package but no target includes them (never backed up): ${toString orphanServices}. List them in a target, or set backup.enable = false.";
          }
          {
            assertion = lib.all (svc: svc.backup.package != null) (lib.attrValues servicesWithBackup);
            message = "Services set backup.enable without a backup.package: ${
              toString (lib.attrNames (lib.filterAttrs (_: svc: svc.backup.package == null) servicesWithBackup))
            }";
          }
          {
            assertion = doublePruned == [ ];
            message = "More than one backup target prunes the same repository: ${toString doublePruned}. rustic takes no repository lock, so concurrent prunes can read a pack the other is deleting; leave prune on exactly one target.";
          }
        ];

      # A content-less target is allowed (e.g. a repo connectivity test) but usually a mistake.
      warnings =
        let
          empty = lib.attrNames (lib.filterAttrs (_: t: t.bindings == { } && t.services == [ ] && t.hooks == { }) activeTargets);
        in
        lib.optional (empty != [ ]) "Backup target(s) snapshot an empty tree (no bindings/services/hooks): ${toString empty}";

      # Manual restores and `rustic tag` run against the same generated profile as the timer.
      environment.systemPackages = [ pkgs.rustic ];

      selfhost.tasks.backup.systemdServices = lib.concatMap (name: [
        "homelab-backup-${name}"
        "homelab-backup-${name}-verify"
      ]) (lib.attrNames activeTargets);

      systemd.services = lib.listToAttrs (
        lib.mapAttrsToList mkBackupService activeTargets ++ lib.mapAttrsToList mkVerifyService activeTargets
      );

      systemd.timers = lib.listToAttrs (
        lib.mapAttrsToList (name: t: mkTimer name "" t.backupSchedule) activeTargets
        ++ lib.mapAttrsToList (name: t: mkTimer name "-verify" t.verifySchedule) activeTargets
      );

      systemd.tmpfiles.rules = [
        "d ${stateDir} 0750 root root -"
      ]
      ++ lib.concatLists (
        lib.mapAttrsToList (name: _: [
          "d ${targetRoot name} 0750 root root -"
          "d ${targetSrc name} 0750 root root -"
          "d ${targetExtras name} 0750 root root -"
        ]) activeTargets
      );

      environment.etc = lib.concatMapAttrs (
        name: t:
        {
          "rustic/${name}.toml".source = mkRusticProfile name t;
        }
        // lib.optionalAttrs (t.backendCredentialsFile != null) {
          "rustic/${name}-secrets.toml".source = t.backendCredentialsFile;
        }
      ) activeTargets;
    })
  ];
}
