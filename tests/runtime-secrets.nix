# Runtime secrets: generated out of the store with their mode, generateOnce guards its data, homelab-secrets reads them.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-runtime-secrets";

  nodes.machine = {
    imports = [ common ];
    selfhost.runtimeSecrets = {
      probe-secret = { };
      # Guarded on a dir the test drives by hand, so the branches below are deterministic.
      test-guarded.onMissing.generateOnce = "/var/lib/guard-data";
    };
  };

  testScript = ''
    machine.wait_for_unit("homelab-runtime-secrets.service")
    machine.succeed("stat -c %a /var/lib/homelab-secrets/probe-secret | grep -qx 400")

    # generateOnce: first boot has no guarded data, so the secret is generated.
    machine.succeed("test -e /var/lib/homelab-secrets/test-guarded")

    # Data present + secret lost: leave it absent (a new value would orphan the data) and log why.
    machine.succeed("mkdir -p /var/lib/guard-data && touch /var/lib/guard-data/db")
    machine.succeed("rm /var/lib/homelab-secrets/test-guarded")
    machine.systemctl("restart homelab-runtime-secrets.service")
    machine.wait_for_unit("homelab-runtime-secrets.service")
    machine.fail("test -e /var/lib/homelab-secrets/test-guarded")
    assert "still holds data it protects" in machine.succeed("journalctl -u homelab-runtime-secrets.service")

    # Data gone (empty guard): safe to regenerate.
    machine.succeed("rm -rf /var/lib/guard-data")
    machine.systemctl("restart homelab-runtime-secrets.service")
    machine.wait_for_unit("homelab-runtime-secrets.service")
    machine.succeed("test -e /var/lib/homelab-secrets/test-guarded")

    # Assert on captured output, not `grep -q`: under pipefail an early close makes nushell exit non-zero.
    assert "other" in machine.succeed("homelab-secrets ls")  # by app; an app-less secret groups under other
    assert "probe-secret" in machine.succeed("homelab-secrets ls probe-secret")
    assert machine.succeed("homelab-secrets cat probe-secret") == machine.succeed(
        "cat /var/lib/homelab-secrets/probe-secret"
    ), "homelab-secrets cat diverged from the file"
    machine.fail("homelab-secrets cat no-such-secret")

    # Ownership drift is reported rather than tolerated, and the generator heals it on its next run.
    machine.succeed("chmod 0644 /var/lib/homelab-secrets/probe-secret")
    assert "drift" in machine.succeed("homelab-secrets ls probe-secret")
    machine.systemctl("restart homelab-runtime-secrets.service")
    machine.wait_for_unit("homelab-runtime-secrets.service")
    assert "ok" in machine.succeed("homelab-secrets ls probe-secret")
  '';
}
