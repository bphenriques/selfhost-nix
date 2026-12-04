# The README's example, evaluated as written, so it cannot drift from the options.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;
  block = builtins.match ".*```nix\n([^`]*)```.*" (builtins.readFile ../README.md);
  cfg = evalConfig (import (builtins.toFile "readme-example.nix" (lib.head block)));
  failed = lib.filter (a: !a.assertion) cfg.assertions;
in
assert lib.assertMsg (block != null) "README.md has no nix example";
assert lib.assertMsg (failed == [ ]) "README example: ${lib.concatMapStringsSep "; " (a: a.message) failed}";
assert cfg.system.build.toplevel.drvPath != null;
pkgs.runCommand "selfhost-readme-example-eval" { } "touch $out"
