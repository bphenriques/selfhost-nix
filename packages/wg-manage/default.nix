{ lib, pkgs, ... }:
pkgs.writers.writeNuBin "wg-manage-bin" {
  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [
      pkgs.wireguard-tools
      pkgs.qrencode
      pkgs.coreutils
    ])
  ];
} ./script.nu
