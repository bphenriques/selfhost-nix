# Explicit module set (schemas are composed into the service registry, not imported here).
{
  imports = [
    ./services-registry.nix
    ./tasks-registry.nix
    ./users.nix
    ./service-accounts.nix
    ./release.nix
    ./runtime-secrets.nix
    ./dashboards/tiles.nix

    ./ingress/ingress.nix
    ./ingress/traefik.nix
    ./auth/oidc.nix
    ./auth/forwardauth.nix
    ./auth/pocket-id.nix
    ./auth/oidc-rotation.nix
    ./auth/tinyauth.nix
    ./storage/smb.nix
    ./storage/shares.nix
    ./mail/mail.nix
    ./monitoring/monitoring.nix
    ./monitoring/alertmanager.nix
    ./backup/backup.nix
    ./notify/notify.nix
    ./notify/ntfy.nix

    # First-party apps (selfhost.apps.<name>): bundled apps on top of the framework, each default-off.
    ./services/arr
    ./services/bazarr
    ./services/bentopdf
    ./services/cleanuparr
    ./services/coturn
    ./services/couchdb
    ./services/desec
    ./services/filebrowser-quantum
    ./services/filebrowser-quantum/selfhost.nix
    ./services/gitea
    ./services/homepage
    ./services/immich
    ./services/jellyfin
    ./services/kavita
    ./services/miniflux
    ./services/open-webui
    ./services/papra
    ./services/paperless
    ./services/radicale
    ./services/romm
    ./services/seerr
    ./services/transmission
    ./services/wireguard
  ];
}
