{ pkgs, ... }:
pkgs.writers.writeNuBin "immich-configure" ./configure.nu
