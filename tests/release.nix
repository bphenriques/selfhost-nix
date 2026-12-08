# The branch's release constant matches its pinned nixpkgs, so a nixpkgs bump past a branch-off fails here.
{ pkgs, evalConfig }:
let
  cfg = evalConfig { selfhost.apps.bentopdf.enable = true; };
  mismatch = pkgs.lib.filter (pkgs.lib.hasInfix "tracks nixpkgs") cfg.warnings;
in
assert pkgs.lib.assertMsg (mismatch == [ ]) (toString mismatch);
pkgs.runCommand "selfhost-release-eval" { } "touch $out"
