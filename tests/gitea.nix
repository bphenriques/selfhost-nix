# Gitea with a real Pocket-ID and no ingress must still start; also admin reconcile, SSH off and source preservation.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-gitea";

  nodes.machine =
    { config, pkgs, ... }:
    {
      imports = [ common ];

      environment.systemPackages = [ pkgs.sqlite ]; # for the OIDC-linked DB simulation below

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

        # Promoted through the per-app override: `admin` is gitea's bootstrap superuser, and there is one fleet admin.
        users.alice = {
          email = "alice@test.local";
          firstName = "Alice";
          lastName = "User";
          groups = [ config.selfhost.groups.users ];
          auth.oidc.enable = false;
          services.gitea = {
            enable = true;
            admin = true; # override: gitea site-admin without being a fleet admin
          };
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

      # alice reconciled to site-admin from the fleet isAdmin: proves the admin-API PATCH works here.
      machine.succeed("runuser -u gitea -- ${gitea} admin user list --admin | grep -qw alice")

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

      # An OIDC-linked account keeps its source through an admin change: source_id is echoed, never reset to 0.
      machine.succeed("runuser -u gitea -- ${gitea} admin auth add-smtp --name ext --host localhost --port 587 --skip-verify")
      src = machine.succeed("runuser -u gitea -- ${gitea} admin auth list --vertical-bars | grep -w ext | cut -d'|' -f1 | tr -d ' '").strip()
      db = "/var/lib/gitea/data/gitea.db"
      machine.succeed("sqlite3 " + db + " \"UPDATE user SET login_source=" + src + ", login_type=3, login_name='alice-ext', is_admin=0 WHERE name='alice'\"")
      machine.systemctl("restart gitea-configure.service")
      machine.wait_for_unit("gitea-configure.service")
      row = machine.succeed("sqlite3 " + db + " \"SELECT is_admin || '|' || login_source || '|' || login_type FROM user WHERE name='alice'\"").strip()
      assert row == "1|" + src + "|3", f"alice should be re-promoted with her source preserved, got: {row} (src={src})"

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
      machine.succeed("systemctl reset-failed gitea-configure.service")  # this is the test's fourth start: past the unit's burst
      machine.systemctl("restart gitea-configure.service")
      machine.wait_for_unit("gitea-configure.service")
      machine.succeed("journalctl -u gitea-configure.service | grep \"Converted 'ci' to a bot\"")
      machine.succeed("runuser -u gitea -- ${gitea} admin user list | grep -w ci | grep -qw Bot")
      machine.succeed("${pkgs.curl}/bin/curl -sf ${giteaUrl}/ci.keys | grep AAAAC3NzaC1lZDI1NTE5AAAAIMdeA2 >/dev/null")
    '';
}
