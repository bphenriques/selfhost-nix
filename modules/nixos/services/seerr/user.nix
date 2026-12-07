# Seerr's per-user surface, kept beside the app rather than in core's user schema.
{ lib, ... }:
{
  options.selfhost.users = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options.services.seerr = {
          enable = lib.mkEnableOption "a Seerr account for this user, imported from Jellyfin";
          permissions = {
            autoApprove = lib.mkEnableOption "auto-approval of this user's requests";
            advancedRequests = lib.mkEnableOption "advanced request options, such as the quality profile";
            viewRecentlyAdded = lib.mkEnableOption "the recently added view";
          };
        };
      }
    );
  };
}
