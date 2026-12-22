# Jellyfin

Jellyfin refuses to start with under 2 GiB free in its data directory, and aborts with a core dump.

## Encoding takes one writer

`apps.jellyfin.encoding` merges onto what Jellyfin holds. `services.jellyfin.hardwareAcceleration` and
`transcoding` write `encoding.xml` from an 18-element template (with `forceEncodingConfig`), resetting the
other 20-odd fields. Set both and every restart leaves another `encoding.xml.backup-<timestamp>`.

`EnableHwEncoding` and `EnableHwDecoding` exist on `TrickplayOptions`, not `EncodingOptions`, where they
are `EnableHardwareEncoding` and `HardwareDecodingCodecs`. Jellyfin drops unknown fields silently.

## Reconcile

Branding, encoding, trickplay and a user's `policy` merge onto what Jellyfin holds. A library's name is its
identity, so renaming one creates a second library. Nothing is deleted.

`api-contract.json` is checked against the served OpenAPI document in `vm-jellyfin`. Library creation takes
query parameters the contract cannot cover, and fails with a 4xx instead.
