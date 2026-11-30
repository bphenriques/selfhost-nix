{ lib, pkgs, ... }:
pkgs.writers.writeNuBin "send-notification" {
  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [ pkgs.coreutils ])
  ];
} ./script.nu
