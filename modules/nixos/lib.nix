# Internal helpers shared across framework modules.
{ lib }:
{
  # Persistent home of runtime secrets (runtime-secrets.nix); exposed to consumers as `runtimeSecretsDir`.
  secretsDir = "/var/lib/homelab-secrets";

  # Canonical listen address: the `localhost` alias folds into 127.0.0.1 so the two compare equal.
  normalizeHost = host: if host == "localhost" then "127.0.0.1" else host;

  # A wildcard bind occupies every address on its port, so it overlaps any sibling there.
  isWildcard =
    host:
    lib.elem host [
      "0.0.0.0"
      "::"
    ];

  # Addresses this host binds itself; anything else names a remote target that holds no local socket.
  bindsLocally =
    host:
    lib.elem host [
      "127.0.0.1"
      "localhost"
      "::1"
      "0.0.0.0"
      "::"
    ];

  # From a builtins.groupBy result, the buckets that hold more than one element.
  collisions = lib.filterAttrs (_: group: lib.length group > 1);

  # The canonical groups plus any a user holds, so a custom group is nameable once used while typos fail.
  knownGroups = cfg: lib.unique (lib.attrValues cfg.groups ++ lib.concatMap (u: u.groups) (lib.attrValues cfg.users));

  # A first-party *arr on this host already holds these, so a consumer reads them back; only a remote one spells them out.
  arrLink = cfg: consumer: name: displayName: fallbackPort: {
    options =
      let
        local = cfg.apps.${name}.enable;
      in
      {
        host = lib.mkOption {
          type = lib.types.str;
          default = if local then cfg.services.${name}.host else "127.0.0.1";
          defaultText = lib.literalMD "the local ${displayName}'s host when `apps.${name}.enable`";
          description = "${displayName} host reachable from ${consumer}.";
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = if local then cfg.services.${name}.port else fallbackPort;
          defaultText = lib.literalMD "the local ${displayName}'s port when `apps.${name}.enable`";
          description = "${displayName} port.";
        };
        baseUrl = lib.mkOption {
          type = lib.types.str;
          default = "/";
          description = "${displayName} URL base.";
        };
        apiKeyFile = lib.mkOption {
          type = lib.types.str;
          default =
            if local then
              cfg.apps.${name}.apiKeyFile
            else
              throw "selfhost.apps.${lib.toLower consumer}.${name}.apiKeyFile must be set: apps.${name} does not run here, so its key is not ours to know.";
          defaultText = lib.literalMD "the local ${displayName}'s generated API key when `apps.${name}.enable`";
          description = "Path to ${displayName}'s API key.";
        };
      };
  };
}
