# Operations

Runbooks and traps the options cannot carry. Per-app notes live in a `README.md` beside each app's module.

## Overriding what the framework sets

Bundled apps and providers own their upstream `services.<name>`. Adding a key works. Replacing one the
framework sets needs `lib.mkForce`, since both are definitions of the same option.

Any edge you wire yourself must strip client-supplied identity headers, or they are spoofable.

## OIDC clients

Nix owns Pocket-ID's clients. Provisioning deletes any client no `selfhost.services` entry declares, one
made in Pocket-ID's UI included, since a forgotten client keeps a live secret. Register an app you wire
yourself as an entry with `access.model = "oidc"`.

## Containers

Publish to loopback. Podman and docker DNAT published ports ahead of the firewall's input rules, so a port
on `0.0.0.0` is reachable from the LAN whatever the firewall says:

```nix,ignore
virtualisation.oci-containers.containers.<name>.ports = [ "127.0.0.1:${toString svc.port}:8080" ];
```

With `--network=host` the app's own bind address is the only boundary. Set it to `127.0.0.1`.

## Reading a secret

`homelab-secrets ls [<filter>]` lists generated secrets per app. `sudo homelab-secrets cat <name>` prints one.

`STATUS` is worth reading:

- `missing`: the file is not there, and `cat` names the unit that should have made it.
- `unknown`: the file sits under a root-only directory. Run `sudo homelab-secrets ls`.
- `drift`: owner or mode differ from what was declared, as after a hand-restore. The generator fixes it on
  its next run, which is the next reboot unless you restart it.

Generated account passwords (Radicale, CouchDB, SMB) are read once with `cat` and handed over out of band.

## Key rotation

| Secret | How it rotates |
|---|---|
| OIDC client secrets | `oidc-rotate [<client>]`, or the `rotation` timer. The previous secret stays valid until the next rotation, so run it twice to revoke a leaked one. A failed rotation changes nothing. |
| Random secrets (`onMissing = "regenerate"`) | Delete the file, then `systemctl restart homelab-runtime-secrets.service`. A rebuild alone does nothing: the unit is a `RemainAfterExit` oneshot. |
| Data-bound keys (`onMissing.generateOnce`) | Never automatic. Remove the key together with the data at the path `generateOnce` names, then restart the unit above. |
| Externally-synced secrets (`onMissing = "warn"`) | In your own store. |
| Pocket-ID's ID-token key | `pocket-id key-rotate --alg <alg> --yes` under the service's environment, restart it, and set `auth.oidc.provider.signingAlgorithm` to match. Every session ends. |

`generateOnce` exists because a fresh key orphans the data it was meant to open. If the key is gone while
its data is still there, the secret stays absent and the log says why. Restore the key instead.

## Restore and disaster recovery

There is no restore command: in a disaster the host is gone, and any wrapper with it.

**What a snapshot holds.** Each `backup.targets.<name>` is a rustic repository with its profile at
`/etc/rustic/<name>.toml`. A snapshot holds the target's `bindings` (mounted read-only) and each hook's
output under `extras/<hook>`. A hook output is material to replay: a database dump is imported, not copied
over a running database.

**Sharing a repository.** Snapshots are scoped by host and target, so hosts can share a repository. rustic
takes no lock and concurrent prunes are unsafe, so exactly one host sets `prune`. Renaming a host leaves its
old snapshots outside every scope, to be removed by id.

**Hold out of band**, or the rest is unrecoverable:

- the secrets-backend master key (sops/age).
- every `generateOnce` key, such as Pocket-ID's encryption key. Runtime secrets are not backed up unless
  bound into a target.

**Recovery order.**

1. Rebuild the host and restore the secrets backend.
2. Put the `generateOnce` keys back into `/var/lib/homelab-secrets` before their services start.
3. `nixos-rebuild switch`. Disposable secrets regenerate, OIDC users and clients re-provision.
4. Restore data with `rustic -P <name> snapshots` and `rustic -P <name> restore <id> --to <dest>`, then
   replay hook outputs. On a bare machine, rebuild the repository string and credentials from your secrets
   store first.
