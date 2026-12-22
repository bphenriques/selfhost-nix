# The branch the VM test leaves out: federation through the provider's client.
{ pkgs, evalConfig }:
let
  inherit (pkgs) lib;

  cfg = evalConfig {
    selfhost = {
      auth.oidc.pocket-id.enable = true;
      apps.kavita.enable = true;
    };
  };

  kavita = cfg.services.kavita;
  check = msg: cond: lib.assertMsg cond "kavita: ${msg}";
in
assert check "federates when a provider is active" (cfg.selfhost.services.kavita.access.model == "oidc");
assert check "the client id and secret reach Kavita as credentials" (
  kavita.credentials ? oidc_id && kavita.settings.OpenIdConnectSettings.ClientId == "@oidc_id@"
);
pkgs.runCommand "selfhost-kavita-eval" { } "touch $out"
