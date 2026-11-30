{ lib, pkgs, ... }:
pkgs.writers.writeNuBin "ntfy-manage-bin" {
  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [
      pkgs.coreutils
      pkgs.ntfy-sh
    ])
  ];
} ./script.nu
