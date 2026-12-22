# Seerr links only the local *arr apps, so a link set for one that is off fails instead of being ignored.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  cfg = evalConfig {
    selfhost.apps = {
      jellyfin.enable = true;
      seerr = {
        enable = true;
        radarr = {
          rootFolder = "/srv/movies";
          qualityProfile = "Any";
        };
      };
    };
  };

  failed = map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
in
assert lib.assertMsg (lib.any (lib.hasPrefix "selfhost.apps.seerr.radarr is set") failed)
  "seerr: a radarr link with apps.radarr off must fail, got: ${toString failed}";
pkgs.runCommand "selfhost-seerr-eval" { } "touch $out"
