# Gitea with a real Pocket-ID and no ingress must still start; also accounts, bots, keys and SSH off.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-gitea";

  nodes.machine =
    { config, pkgs, ... }:
    {
      imports = [ common ];

      environment.systemPackages = [ pkgs.sqlite ]; # reads the OIDC source's stored config

      selfhost = {

        # Pocket-ID needs mail configured; nothing is actually sent in this test.
        mail = {
          host = "smtp.test.local";
          port = 587;
          from = "admin@test.local";
          user = "admin@test.local";
          tls = "starttls";
          passwordFile = builtins.toFile "smtp-pw" "dummy";
        };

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

        # A service account: Gitea account and SSH key, no Unix identity; the key's comment checks comment-less matching.
        serviceAccounts.ci = {
          description = "CI bot";
          services.gitea = {
            enable = true;
            sshKeys = [
              {
                key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMdeA2/9yRvM9z2Eu+UygBHSDJEqP2MnQAvmBYSj5lM2 ci@test";
              }
            ];
          };
        };
      };
    };

  testScript =
    { nodes, ... }:
    let
      gitea = "${nodes.machine.services.gitea.package}/bin/gitea -c /var/lib/gitea/custom/conf/app.ini";
      giteaUrl = nodes.machine.selfhost.services.gitea.url;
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

      # The service account came from selfhost.serviceAccounts and is a bot.
      machine.succeed("runuser -u gitea -- ${gitea} admin user list | grep -w ci | grep -qw Bot")
      machine.succeed("journalctl -u gitea-configure.service | grep \"Created bot 'ci'\"")
      # unixAccount.enable is off for it, so no Unix user was created alongside.
      machine.fail("getent passwd ci")

      # Its key registered, read back through the same unauthenticated view the reconcile uses.
      machine.succeed("${pkgs.curl}/bin/curl -sf ${giteaUrl}/ci.keys | grep AAAAC3NzaC1lZDI1NTE5AAAAIMdeA2 >/dev/null")

      # the ephemeral admin token was minted (it can't be revoked here: gitea basic auth is disabled).
      machine.succeed("journalctl -u gitea-configure.service | grep 'Ephemeral admin token left in place'")

      # the built-in SSH server is off by default: nothing listening on 2222.
      machine.fail("ss -tlnH 'sport = :2222' | grep ':2222'")

      # A steady-state reconcile finds no delta and mints no token, which also proves key idempotency.
      before = machine.succeed("journalctl -u gitea-configure.service | grep -c 'Ephemeral admin token left in place' || true").strip()
      machine.systemctl("restart gitea-configure.service")
      machine.wait_for_unit("gitea-configure.service")
      after = machine.succeed("journalctl -u gitea-configure.service | grep -c 'Ephemeral admin token left in place' || true").strip()
      assert after == before, f"steady-state reconcile minted a token (before={before}, after={after})"
      created = machine.succeed("journalctl -u gitea-configure.service | grep -c \"Created bot 'ci'\"").strip()
      assert created == "1", f"bot ci was created {created} times"
      # Regression: gitea 28.3 lists bots, so a reconcile that reads presence alone re-converts on every run.
      converted = machine.succeed("journalctl -u gitea-configure.service | grep -c \"Converted 'ci' to a bot\" || true").strip()
      assert converted == "0", f"steady-state reconcile re-converted bot ci {converted} times"

      # A service account that predates bots is an individual: the reconcile converts it, keeping its key.
      machine.succeed("runuser -u gitea -- ${gitea} admin user change-type --username ci --user-type User")
      machine.succeed("runuser -u gitea -- ${gitea} admin user list | grep -w ci | grep -qw User")
      machine.succeed("systemctl reset-failed gitea-configure.service")  # the test's fourth start: past the unit's burst
      machine.systemctl("restart gitea-configure.service")
      machine.wait_for_unit("gitea-configure.service")
      machine.succeed("journalctl -u gitea-configure.service | grep \"Converted 'ci' to a bot\"")
      machine.succeed("runuser -u gitea -- ${gitea} admin user list | grep -w ci | grep -qw Bot")
      machine.succeed("${pkgs.curl}/bin/curl -sf ${giteaUrl}/ci.keys | grep AAAAC3NzaC1lZDI1NTE5AAAAIMdeA2 >/dev/null")
    '';
}
