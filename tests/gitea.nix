# Gitea with a real Pocket-ID and no ingress must still start; also accounts, the admin password and SSH off.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-gitea";

  nodes.machine =
    { config, pkgs, ... }:
    {
      imports = [ common ];

      environment.systemPackages = [ pkgs.sqlite ]; # reads the OIDC source's stored config

      selfhost = {
        auth.oidc.pocket-id.enable = true;
        apps.gitea.enable = true;

        # Site-admin comes from the admin group at sign-in, never from the reconcile.
        users.alice = {
          email = "alice@test.local";
          firstName = "Alice";
          lastName = "User";
          groups = [ config.selfhost.groups.users ];
          auth.oidc.enable = false;
          services.gitea.enable = true;
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      gitea = "${nodes.machine.services.gitea.package}/bin/gitea -c /var/lib/gitea/custom/conf/app.ini";
    in
    ''
      machine.wait_for_unit("pocket-id.service")
      machine.wait_for_unit("pocket-id-provision-client-gitea.service")

      # gitea starts even though the OIDC discovery is unreachable (no ingress here): provisioning is
      # non-fatal, so the cert-race that blocked first boot no longer does.
      machine.wait_for_unit("gitea.service")
      machine.wait_for_unit("gitea-configure.service")
      machine.succeed("journalctl -u gitea.service | grep 'OIDC provider unreachable'")

      machine.succeed("runuser -u gitea -- ${gitea} admin user list | grep -qw alice")
      machine.fail("runuser -u gitea -- ${gitea} admin user list --admin | grep -qw alice")
      # With the provider reachable (here directly, standing in for the ingress), the OIDC source is written with
      # the admin group, which sets or clears site-admin at each sign-in.
      machine.succeed(
          "mkdir -p /run/systemd/system/gitea.service.d"
          " && printf '[Service]\\nEnvironment=OIDC_DISCOVERY_URL=http://127.0.0.1:8094/.well-known/openid-configuration\\n' > /run/systemd/system/gitea.service.d/discovery.conf"
          " && systemctl daemon-reload && systemctl restart gitea.service"
      )
      machine.wait_for_unit("gitea.service")
      source = machine.succeed("sqlite3 /var/lib/gitea/data/gitea.db \"SELECT cfg FROM login_source WHERE type = 6\"")
      assert '"AdminGroup":"${nodes.machine.selfhost.groups.admin}"' in source, source
      assert '"GroupClaimName":"groups"' in source, source

      # the built-in SSH server is off by default: nothing listening on 2222.
      machine.fail("ss -tlnH 'sport = :2222' | grep ':2222'")

      # The CLI takes the password on its command line, so a steady-state run leaves it alone.
      machine.systemctl("restart gitea-configure.service")
      machine.wait_for_unit("gitea-configure.service")
      machine.succeed("journalctl -u gitea-configure.service | grep -q 'Admin password up to date'")
      machine.fail("journalctl -u gitea-configure.service | grep -q 'Admin password reconciled'")

      # ...and a changed secret is applied.
      machine.succeed("echo rotated-admin-password > /var/lib/homelab-secrets/gitea-admin-password")
      machine.succeed("systemctl reset-failed gitea-configure.service")  # the test's fourth start: past the unit's burst
      machine.systemctl("restart gitea-configure.service")
      machine.wait_for_unit("gitea-configure.service")
      machine.succeed("journalctl -u gitea-configure.service | grep -q 'Admin password reconciled'")
    '';
}
