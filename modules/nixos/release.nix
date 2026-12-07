# The nixpkgs release this branch tracks: main follows nixos-unstable, each release-YY.MM branch its stable channel.
{ config, lib, ... }:
let
  release = "26.11";
  cfg = config.selfhost;
in
{
  options.selfhost.enableNixpkgsReleaseCheck = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Warn when nixpkgs is a different release from the one this selfhost-nix branch tracks.";
  };

  # Only once something is registered, so importing the framework stays inert.
  config = lib.mkIf (cfg.enableNixpkgsReleaseCheck && cfg.services != { } && lib.trivial.release != release) {
    warnings = [
      ''
        selfhost-nix on this branch tracks nixpkgs ${release}, but your nixpkgs is ${lib.trivial.release}.
        Follow the matching branch: main for nixos-unstable, release-${lib.trivial.release} for that stable release.
        To silence this, set selfhost.enableNixpkgsReleaseCheck = false.
      ''
    ];
  };
}
