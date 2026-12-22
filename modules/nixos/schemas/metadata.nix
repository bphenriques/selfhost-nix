{ name, lib, ... }:
{
  options = {
    name = lib.mkOption {
      type = lib.types.str;
      default = name;
      defaultText = lib.literalMD "`<name>`";
      readOnly = true;
      description = "Registry identifier: the attribute name (read-only).";
    };

    displayName = lib.mkOption {
      type = lib.types.str;
      default = name;
      description = "Human-readable name (defaults to attribute name)";
    };

    # Descriptive metadata mirroring nixpkgs `meta`; `category` is selfhost's own grouping key.
    meta = {
      description = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Short description (nixpkgs `meta.description`); shown under the name on a dashboard tile. Empty renders no subtitle.";
      };

      homepage = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Upstream project homepage (nixpkgs `meta.homepage`).";
      };

      category = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Canonical grouping key; a consumer surface (e.g. a landing page) groups services by this.";
      };
    };
  };
}
