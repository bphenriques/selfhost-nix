# selfhost-nix

[![Nix Flakes](https://img.shields.io/badge/Nix-flakes-5277C3?logo=nixos&logoColor=white)](https://nixos.org/)
[![Docs](https://img.shields.io/badge/docs-site-blue)](https://bphenriques.github.io/selfhost-nix)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue)](LICENSE)

Opinionated NixOS flake for single-admin homelab environments that typically repeatedly deal with reverse proxy, authentication/authorization, runtime secrets, backups, monitoring and notifications.

Example:
```nix
{
  selfhost = {
    ingress.domain                   = "home.example.com";
    ingress.traefik.enable           = true; # reverse proxy + TLS
    ingress.acme = {                         # certificates via a DNS challenge
      email = "admin@example.com";
      dns01.provider = "cloudflare";
      dns01.credentialsEnvFile = "/run/secrets/acme.env";
    };
    auth.oidc.pocket-id.enable       = true; # SSO (OIDC)
    auth.forwardAuth.tinyauth.enable = true; # forward-auth gateway
    notify.ntfy.enable               = true; # notifications
    monitoring.enable                = true; # metrics + alerting

    apps.miniflux.enable = true; # served at miniflux.home.example.com, with SSO, a health probe and a homepage tile
  };
}
```

Every option is in the [options reference](https://bphenriques.github.io/selfhost-nix/options.html). Runbooks and traps are in [Operations](https://bphenriques.github.io/selfhost-nix/operations.html), and each app with one keeps a README beside its module.

I created it to support my own [homelab](https://github.com/bphenriques/dotfiles) and learn more about self-hosting. It is open by design and if this project intrigues and interests you let me know!

> [!WARNING]
> Built for a private network (LAN or VPN). Nothing here is hardened for the public internet, and exposing a service is a decision you own.

> [!NOTE]
> For a mature alternative with a different approach, consider [`nix-podman-stacks`](https://github.com/Tarow/nix-podman-stacks).

## Model

- `selfhost.services.<name>` registers a service: route, auth, dashboard tile, healthcheck, backup hook. Registering does not run it.
- `selfhost.apps.<name>.enable` runs a bundled app with all of that wired.
- `access.model` says who authenticates a service's users, and has no default for an entry with a port, so nothing goes up ungated by omission.
- Secrets are file paths, never values. Generated ones live under `/var/lib/homelab-secrets`.
- Importing the module changes nothing until something is enabled.

## Versions

Like home-manager, a branch per NixOS release, each tested against its nixpkgs:

| Branch | nixpkgs | |
| --- | --- | --- |
| `main` | nixos-unstable | recommended: features and fixes land here first |
| `release-26.11` | nixos-26.11 | fixes and security, backported best-effort |

A mismatch warns at evaluation, and `selfhost.enableNixpkgsReleaseCheck = false` silences it.

## Development

```bash
nix fmt                                                 # format + lint (treefmt)
nix build -L .#checks.x86_64-linux.app-radicale-eval    # eval one app (app-<name>-eval)
nix build -L .#checks.x86_64-linux.vm-core              # run a single VM test
nix flake check -L                                      # everything, VM tests included (Linux + KVM)
nix build .#docs                                        # docs site → result/index.html
```

Conventions live in [`AGENTS.md`](AGENTS.md).

## Support

I don't expect anything back but if it saved you time and you feel like it, [buy me a coffee](https://buymeacoffee.com/bphenriques) ☕

## AI Disclaimer

I drive the architecture, the design, and the scope. AI has been invaluable to learn and iterate faster. I still take pride in giving my own voice to documentation and tweaking code by hand.
