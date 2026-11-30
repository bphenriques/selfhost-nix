{ lib, pkgs, ... }:
pkgs.writers.writeNuBin "pocket-id-manage-bin" {
  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [ pkgs.coreutils ])
  ];
} ./script.nu
