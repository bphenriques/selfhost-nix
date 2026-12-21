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

For more info check the [docs](https://bphenriques.github.io/selfhost-nix), including the set of [bundled services](https://bphenriques.github.io/selfhost-nix/apps.html) via `selfhost.apps.<name>.enable`.

I created it to support my own [homelab](https://github.com/bphenriques/dotfiles) and learn more about self-hosting. It is open by design and if this project intrigues and interests you let me know!


> [!NOTE]
> For a mature alternative with a different approach, consider [`nix-podman-stacks`](https://github.com/Tarow/nix-podman-stacks).

## Versions

Like home-manager, a branch per NixOS release, each tested against its nixpkgs:

| Branch | nixpkgs | |
| --- | --- | --- |
| `main` | nixos-unstable | recommended: features and fixes land here first |
| `release-26.11` | nixos-26.11 | fixes and security, backported best-effort |

A mismatch warns at evaluation, and `selfhost.enableNixpkgsReleaseCheck = false` silences it.

## Out of Scope

- **Public Exposure**: the _how_ will vary from case-to-case. At the end, it has to be an informed and deliberate choice considering the risks.
- **Containers**: makes networking tricky at times between nixpkgs services and containers.

## Support

I don't expect anything back but if it saved you time and you feel like it, [buy me a coffee](https://buymeacoffee.com/bphenriques) ☕

## AI Disclaimer

I drive the architecture, the design, and the scope. AI has been invaluable to learn and iterate faster. I still take pride in giving my own voice to documentation and tweaking code by hand.

## License

MIT
