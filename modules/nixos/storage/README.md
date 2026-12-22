# Storage

## SMB server (`storage.shares.smb`)

`access.users` takes precedence over the groups for that person: `"ro"` downgrades, `"none"` revokes.

smbd drops to the connecting principal, so the files need a group every principal of a tree belongs to.
That group is the host's to choose, typically a setgid group per tree with `force group` on each share.

Windows "Previous Versions" is the host's to add with `shadow_copy2`. `shadow:format` must match a whole
snapshot name, or nothing surfaces.

Clients must speak SMB 3.1.1.

## SMB client (`storage.mounts.smb`)

Converting a share that a previous generation boot-mounted takes one reboot: systemd cannot install autofs
over a mounted path.
