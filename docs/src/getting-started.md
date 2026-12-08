# Getting started

> ⚠️ **These services are meant for a private network: LAN or VPN, not the public internet.** The
> defaults harden nothing for internet exposure. Doing it safely is entirely your responsibility and is
> [out of scope](concepts.md#exposure). Don't port-forward `80`/`443` to this host and assume it's safe.

## Add the flake input

```nix,ignore
# flake.nix
inputs.selfhost-nix.url = "github:bphenriques/selfhost-nix";  # nixos-unstable; on nixos-26.11, append /release-26.11
inputs.selfhost-nix.inputs.nixpkgs.follows = "nixpkgs";
```

`main` follows nixos-unstable and is the recommended branch. Each stable NixOS release gets a
`release-YY.MM` branch that takes fixes only, and a mismatch between the branch and your nixpkgs warns at
evaluation.

Import the module into a host:

```nix,ignore
imports = [ inputs.selfhost-nix.nixosModules.default ];
```

## Turn things on

Set `selfhost.ingress.domain` if you route anything publicly, then enable the providers you want:
`ingress.traefik.enable`, `auth.oidc.pocket-id.enable`, `notify.ntfy.enable`, `monitoring.enable`. The
notify provider names no topics, so declare at least one (`notify.topics.<name>`) and point
`notify.defaultTopic` at it. Now
register services with `selfhost.services.<name>`. Registering wires the cross-cutting parts (route,
auth, dashboard tile, healthcheck, secrets). It does **not** run the service. You enable the upstream
`services.<name>` and connect the values it derives.

[Recipes](recipes.md) wires one end to end, [Concepts](concepts.md) explains the model, and
[Bundled apps](apps.md) covers the ones that come ready-wired.

## Prerequisites

- A flake on **nixos-unstable** (`main`) or a stable release (its `release-YY.MM` branch), with
  `selfhost-nix.inputs.nixpkgs.follows = "nixpkgs"`.
- A **secrets backend** ([sops-nix](https://github.com/Mic92/sops-nix), agenix, or plain files). The
  framework is path-based: every secret option takes a **file path**, never a value, so nothing secret
  reaches the Nix store. You wire the paths, and the backend is yours.
