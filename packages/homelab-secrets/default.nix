{ lib, pkgs, ... }:
pkgs.writers.writeNuBin "homelab-secrets-bin" {
  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [ pkgs.coreutils ])
  ];
} ./script.nu
