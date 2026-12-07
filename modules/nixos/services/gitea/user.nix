# Gitea's per-user surface, kept beside the app rather than in core's user schema.
{ lib, ... }:
{
  options.selfhost.users = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options.services.gitea.enable = lib.mkEnableOption "a Gitea account for this user";
      }
    );
  };
}
