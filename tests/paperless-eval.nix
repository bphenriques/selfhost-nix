# The branches the VM test leaves out: federation, paths on a share, Tika and the exporter backup.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  cfg = evalConfig {
    selfhost = {
      mail = {
        host = "smtp.test.local";
        from = "admin@test.local";
        user = "admin@test.local";
        passwordFile = builtins.toFile "smtp-pw" "dummy";
      };
      auth.oidc.pocket-id.enable = true;
      storage.mounts.smb = {
        enable = true;
        hostname = "192.168.1.10";
        credentialsFile = "/run/secrets/stub";
        shares.documents.gid = 5001;
      };
      apps.paperless.enable = true;
      services.paperless.storage.mounts = [ "documents" ];
    };
    services.paperless = {
      mediaDir = "${cfg.selfhost.storage.mounts.smb.shares.documents.localMount}/paperless";
      configureTika = true;
      exporter.enable = true;
    };
  };

  units = cfg.systemd.services;
  withoutTika = evalConfig { selfhost.apps.paperless.enable = true; };
  media = cfg.services.paperless.mediaDir;
  check = msg: cond: lib.assertMsg cond "paperless: ${msg}";
in
assert check "federates when a provider is active" (cfg.selfhost.services.paperless.access.model == "oidc");
assert check "the key generator waits for its env file" (
  lib.elem "homelab-runtime-template-paperless.env.service" units.paperless-secret-key.after
);
assert check "a path on a share is left to its automount" (
  !lib.elem media units.paperless-scheduler.unitConfig.RequiresMountsFor
);
assert check "a path on a share is not created at boot" (
  cfg.systemd.tmpfiles.settings."10-paperless".${media} or { } == { }
);
assert check "Tika and Gotenberg are registered for port collisions" (
  lib.all (n: lib.elem n (map (p: p.name) cfg.selfhost.internal.listeningPorts)) [
    "paperless/tika"
    "paperless/gotenberg"
  ]
);
assert check "the exporter backs up the database" (cfg.selfhost.services.paperless.backup.package != null);
assert check "no Tika unit unless Tika is on" (!(withoutTika.systemd.units ? "tika.service"));
pkgs.runCommand "selfhost-paperless-eval" { } "touch $out"
