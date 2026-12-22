# Immich

Nothing is deleted: dropping a user or library leaves Immich untouched. A library's name is its identity.

OIDC only authenticates. `autoRegister` is off, so a login with no declared account is refused.

Uploads live under `mediaLocation`, which no hook copies. Bind them into a target:

```nix,ignore
selfhost.backup.targets.<name>.bindings = {
  "/immich/library" = "${config.services.immich.mediaLocation}/library";
  "/immich/upload"  = "${config.services.immich.mediaLocation}/upload";
  "/immich/profile" = "${config.services.immich.mediaLocation}/profile";
  "/immich/backups" = "${config.services.immich.mediaLocation}/backups"; # Immich's own nightly DB dump
};
```

Skip `thumbs/` and `encoded-video/`, which Immich regenerates.
