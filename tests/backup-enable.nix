# backup.enable: a hook no target includes fails, false leaves the app out, and enabling one without a hook fails.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  failed =
    extra:
    lib.filter (a: !a.assertion)
      (evalConfig {
        imports = [
          {
            selfhost.apps.kavita.enable = true;
            selfhost.backup.targets.local = {
              repository = "/srv/backup";
              passwordFile = "/run/secrets/stub";
            };
          }
          extra
        ];
      }).assertions;
  mentions = text: lib.any (a: lib.hasInfix text a.message);
in
assert lib.assertMsg (mentions "never backed up" (failed { })) "a hook no target includes must fail";
assert lib.assertMsg (
  failed { selfhost.services.kavita.backup.enable = false; } == [ ]
) "backup.enable = false must opt out";
assert lib.assertMsg (mentions "without a backup.package" (failed {
  selfhost.services.hello = {
    port = 8080;
    access.model = "open";
    backup.enable = true;
  };
})) "backup.enable without a package must fail";
pkgs.runCommand "selfhost-backup-enable-eval" { } "touch $out"
