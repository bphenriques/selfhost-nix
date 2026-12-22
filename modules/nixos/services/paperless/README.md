# Paperless

The framework calls the API as `homelab-admin`. Upstream sets that password only when it creates the
user, so after regenerating the secret run `sudo paperless-manage changepassword homelab-admin`.

A service account with `services.paperless.enable` gets a read-only login. It sees documents shared with
it and any without an owner. Dropping the account turns the login off.

Paths on a selfhost share wait for its automount and are not created at boot, so make them once.

With `exporter.enable` the backup takes a fresh export, which stops Paperless for its duration.
