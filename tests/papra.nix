# Papra: starts on its rendered secret, binds loopback, reports a healthy database, and OCRs with the
# languages the app was given rather than fetching tesseract.js data.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-papra";

  nodes.machine = {
    imports = [ common ];
    selfhost.apps.papra = {
      enable = true;
      ocrLanguages = [ "eng" ];
    };
  };

  testScript = ''
    machine.wait_for_unit("papra.service")
    machine.wait_for_open_port(1221)

    machine.succeed("curl -fsS http://127.0.0.1:1221/api/health | grep -q '\"isEverythingOk\":true'")
    machine.fail("ss -tlnH 'sport = :1221' | grep -vqE '127\.0\.0\.1|::1'")

    # The secret reached the service substituted.
    machine.fail("grep -q PLACEHOLDER /run/homelab-secrets/templates/papra.env")
    machine.succeed("grep -qE '^AUTH_SECRET=[0-9a-f]{96}$' /run/homelab-secrets/templates/papra.env")

    pid = machine.succeed("systemctl show papra.service -p MainPID --value").strip()
    machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ | grep -qx DOCUMENTS_OCR_LANGUAGES=eng")
    machine.succeed(f"tr '\\0' '\\n' < /proc/{pid}/environ | grep '^PATH=' | grep -q tesseract")
  '';
}
