# Service accounts (eval-only): unixAccount gives a system user with its own primary group at the pinned ids.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  cfg = evalConfig {
    selfhost.serviceAccounts.machine-probe = {
      description = "Probe SMB principal";
      unixAccount = {
        enable = true;
        uid = 977;
        gid = 977;
      };
    };
  };
  user = cfg.users.users.machine-probe;
in
assert lib.assertMsg (
  user.isSystemUser && user.uid == 977 && user.group == "machine-probe"
) "machine-probe is not a system user at uid 977 in its own group";
assert lib.assertMsg (cfg.users.groups.machine-probe.gid == 977) "machine-probe's group is not at gid 977";
pkgs.runCommand "selfhost-service-accounts-eval" { } "touch $out"
