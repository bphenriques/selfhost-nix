{ lib, pkgs, ... }:
pkgs.writers.writeNuBin "rustic-manage-bin" {
  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [ pkgs.rustic ])
  ];
} ./script.nu
