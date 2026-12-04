# Apps whose only listener must stay on loopback, since the gateway is all that fronts them.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-loopback-binds";

  nodes.machine = {
    imports = [ common ];
    selfhost.apps.bentopdf.enable = true;
    selfhost.apps.transmission.enable = true;
    selfhost.services.transmission.port = 9091; # pin for a deterministic assertion
  };

  testScript = ''
    for unit, port in [("bentopdf", 8092), ("transmission", 9091)]:
        machine.wait_for_unit(f"{unit}.service")
        machine.wait_for_open_port(port)
        machine.succeed(f"ss -tlnH 'sport = :{port}' | grep -q '127.0.0.1:{port}'")
        machine.fail(f"ss -tlnH 'sport = :{port}' | grep -vqE '127\\.0\\.0\\.1|::1'")

    machine.succeed("curl -fsS http://127.0.0.1:8092/ > /dev/null")
  '';
}
