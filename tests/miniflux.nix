# The per-user settings reconcile, against the bootstrap admin, since a VM cannot drive an OIDC login.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-miniflux";

  nodes.machine =
    { lib, ... }:
    {
      imports = [ common ];
      selfhost = {
        mail = {
          host = "smtp.test.local";
          port = 587;
          from = "admin@test.local";
          user = "admin@test.local";
          tls = "starttls";
          passwordFile = builtins.toFile "smtp-pw" "dummy";
        };
        auth.oidc.pocket-id.enable = true;
        apps.miniflux.enable = true;

        # Make the bootstrap admin ("admin") a reconcile target with a distinctive preference.
        users.admin.auth.oidc.enable = lib.mkForce true;
        users.admin.services.miniflux.settings.theme = "dark_serif";
      };
    };

  testScript =
    { nodes, ... }:
    ''
      machine.wait_for_unit("pocket-id.service")
      machine.wait_for_unit("miniflux.service")
      machine.wait_for_unit("miniflux-configure.service")

      # configure.nu PUT the admin's freeform preference via the API; the reconcile only touches an existing
      # user (the bootstrap admin), so the change reflects back through /v1/users.
      pw = machine.succeed("cat /var/lib/homelab-secrets/miniflux-admin-password").strip()
      machine.wait_until_succeeds(
          f"curl -sf -u admin:{pw} http://127.0.0.1:8081/v1/users | grep dark_serif >/dev/null",
          timeout=60,
      )

      # Admin is mapped from the provider's admin group at sign-in, which needs the groups scope.
      env = machine.succeed("systemctl show miniflux.service -p Environment")
      for setting in ["OAUTH2_ADDITIONAL_SCOPES=groups", "OAUTH2_GROUP_CLAIM=groups", "OAUTH2_ADMIN_GROUP=${nodes.machine.selfhost.groups.admin}"]:
          assert setting in env, env
    '';
}
