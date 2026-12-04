# Every ```nix block in the README and the docs, evaluated per file, so an example cannot drift from
# the options. A block that cannot stand alone (flake inputs, a placeholder, a bare expression) is
# fenced ```nix,ignore instead.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  files = {
    readme = ../README.md;
  }
  // lib.mapAttrs' (name: _: lib.nameValuePair (lib.removeSuffix ".md" name) (../docs/src + "/${name}")) (
    lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".md" name) (builtins.readDir ../docs/src)
  );

  blocksOf = file: map lib.head (lib.filter lib.isList (builtins.split "```nix\n([^`]*)```" (builtins.readFile file)));

  # A function is a module already; an attrset or `let` is a module body; anything else is bare definitions.
  toModule =
    i: text:
    let
      body =
        if builtins.match "[{][^}=;]*[}]:.*" text != null then
          text
        else if builtins.match "([{]|let[[:space:]]).*" text != null then
          "{ config, lib, pkgs, ... }: (${text})"
        else
          "{ config, lib, pkgs, ... }: { ${text} }";
    in
    import (builtins.toFile "doc-example-${toString i}.nix" body);

  # What the examples assume exists: an OIDC provider, the people they name, and the secrets they read.
  fixture =
    { lib, ... }:
    {
      options.sops.secrets = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule { options.path = lib.mkOption { default = "/run/secrets/stub"; }; });
        default = { };
      };
      config.sops.secrets = lib.genAttrs [ "samba/alice-password" "samba/machine-backup-password" ] (_: { });
      config.selfhost.auth.oidc.pocket-id.enable = true;
      config.selfhost.users = lib.genAttrs [ "alice" "bob" "teenager" ] (name: {
        email = "${name}@test.local";
        firstName = name;
        lastName = "Example";
      });
    };

  mkCheck =
    name: file:
    let
      cfg = evalConfig { imports = [ fixture ] ++ lib.imap0 toModule (blocksOf file); };
      failed = lib.filter (a: !a.assertion) cfg.assertions;
    in
    assert lib.assertMsg (failed == [ ]) "${name}.md examples: ${lib.concatMapStringsSep "; " (a: a.message) failed}";
    assert cfg.system.build.toplevel.drvPath != null;
    pkgs.runCommand "selfhost-docs-${name}-eval" { } "touch $out";
in
lib.mapAttrs' (name: file: lib.nameValuePair "docs-${name}-eval" (mkCheck name file)) (
  lib.filterAttrs (_: file: blocksOf file != [ ]) files
)
