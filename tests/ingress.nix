# ingress (eval-only): where Traefik keeps ACME state follows its own dataDir, never a path the framework picks.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  cfg = evalConfig {
    services.traefik.dataDir = "/srv/traefik";
    selfhost.ingress = {
      traefik.enable = true;
      acme = {
        email = "admin@test.local";
        dns01.provider = "cloudflare";
        dns01.credentialsEnvFile = "/run/secrets/stub";
      };
    };
  };
in
assert lib.assertMsg (
  cfg.services.traefik.staticConfigOptions.certificatesResolvers.default.acme.storage == "/srv/traefik/acme.json"
) "ACME state does not follow services.traefik.dataDir";
pkgs.runCommand "selfhost-ingress-eval" { } "touch $out"
