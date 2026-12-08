# Kavita's per-user surface, kept beside the app rather than in core's user schema.
{ lib, ... }:
let
  inherit (lib.importJSON ./api-contract.json) enums;
in
{
  options.selfhost.users = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options.services.kavita = {
          ageRating = lib.mkOption {
            type = lib.types.enum (lib.attrNames enums.AgeRating);
            default = "NotApplicable";
            description = "Highest age rating this user's OIDC account may see, reconciled each run. NotApplicable is no limit.";
          };
          includeUnrated = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Whether this user also sees series with no age rating. It only matters under an ageRating limit.";
          };
          libraries = lib.mkOption {
            type = lib.types.nullOr (lib.types.listOf lib.types.str);
            default = null;
            example = [ "Books" ];
            description = "Declared libraries this user sees, by name. Null is every declared library.";
          };
        };
      }
    );
  };
}
