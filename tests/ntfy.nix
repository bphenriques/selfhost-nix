# ntfy provisioning: publisher tokens and grants come from Nix, readers are runtime state ntfy-manage owns.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-ntfy";

  nodes.machine = {
    imports = [ common ];

    selfhost = {
      notify.ntfy.enable = true;
      notify.topics.probes.public = false;
      notify.topics.alerts.public = false;
      notify.topics.announce.public = true;
      notify.topics.inbox.anonymousPublish = true;

      # A publisher that runs on another host: provisioned here, its token carried across by hand. Two
      # topics, because this host cannot read the other one's config to learn where it routes failures.
      notify.ntfy.remotePublishers.offsite.topics = [
        "probes"
        "announce"
      ];

      # A task publisher (not a system user): its token is still provisioned root-owned. Routing failures
      # elsewhere makes it a two-grant publisher.
      tasks.probe = {
        systemdServices = [ "probe-dummy" ];
        integrations.notify = {
          enable = true;
          topic = "probes";
          failureTopic = "alerts";
        };
      };
    };

    systemd.services.probe-dummy.serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/true";
    };

    # The ACL assertions read the server's own view (CLI) and the provisioned flag (DB).
    environment.systemPackages = [
      pkgs.ntfy-sh
      pkgs.sqlite
    ];
  };

  testScript = ''
    # Provisions in one shot: no failed-then-restarted units.
    machine.wait_for_unit("ntfy-sh.service")
    machine.wait_for_unit("ntfy-provision.service")
    restarts = machine.succeed("systemctl show ntfy-provision.service -p NRestarts --value").strip()
    assert restarts == "0", f"ntfy-provision restarted {restarts}x"

    # Tokens and the auth env land root-owned 0400; non-root consumers read a token via LoadCredential.
    for path in ["notify-publishers/probe", "notify-publishers/offsite", "notify-auth.env"]:
        machine.succeed(f"stat -c '%U:%G %a' /var/lib/homelab-secrets/{path} | grep -qx 'root:root 400'")

    # The generateOnce guard on ntfy's data holds only because the generator runs before its provisioner.
    assert "ntfy-provision.service" in machine.succeed("systemctl show homelab-runtime-secrets.service -p Before --value")
    assert "ntfy-sh.service" in machine.succeed("systemctl show ntfy-provision.service -p Before --value")

    # Declared publishers are provisioned rows, so the server owns them and ntfy-manage never grants.
    acl = machine.succeed("ntfy access")
    assert "write-only access to topic probes" in acl, acl
    # failureTopic is a second grant, not a replacement.
    assert "write-only access to topic alerts" in acl, acl
    # Public means anonymous read; private means no grant at all, which is what deny-all then denies.
    assert "read-only access to topic announce" in acl, acl
    assert "read-only access to topic probes" not in acl, acl
    assert "write-only access to topic inbox" in acl, acl
    provisioned = machine.succeed(
        "sqlite3 /var/lib/ntfy-sh/user.db 'select count(*) from user_access where provisioned = 1'"
    ).strip()
    assert provisioned != "0", "publisher grants are not provisioned rows; the reconcile would not own them"

    # Readers are runtime state: created against the live DB, with no deploy and no provisioned rows.
    added = machine.succeed("ntfy-manage reader add phone")
    assert "probes" in added and "alerts" in added, added
    assert "announce" not in added, "a public topic needs no grant"
    assert "read-only access to topic probes" in machine.succeed("ntfy access phone")
    runtime_rows = machine.succeed(
        "sqlite3 /var/lib/ntfy-sh/user.db \"select count(*) from user_access ua join user u on ua.user_id = u.id where u.user = 'phone' and ua.provisioned = 1\""
    ).strip()
    assert runtime_rows == "0", "reader grants were provisioned; the next reconcile would delete them"

    # Nix owns these names; taking one would be silently overwritten by the next reconcile.
    machine.fail("ntfy-manage reader add probe")
    machine.fail("ntfy-manage reader add admin")
    machine.fail("ntfy-manage reader add phone")
    machine.fail("ntfy-manage reader remove probe")

    # Revocation is one command and takes the grants and tokens with it.
    machine.succeed("ntfy-manage reader remove phone")
    machine.fail("ntfy access phone")
    status = machine.succeed("ntfy-manage status")
    assert "announce" in status and "probe" in status, status

    # A token under the 0700 publisher dir is unreadable to an unprivileged caller, not absent: calling
    # that "missing" would report a secret gone while it sits there.
    unpriv = "su -s /bin/sh nobody -c '/run/current-system/sw/bin/homelab-secrets"
    denied = machine.succeed(f"{unpriv} ls notify/probe'")
    assert "unknown" in denied and "missing" not in denied, denied
    machine.fail(f"{unpriv} cat notify/probe'")
  '';
}
