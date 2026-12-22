# Monitoring concern: Prometheus comes up and the auto-generated blackbox healthcheck probes a
# registered service successfully.
{
  pkgs,
  common,
  hello,
}:
pkgs.testers.runNixOSTest {
  name = "selfhost-monitoring";

  nodes.machine = {
    imports = [
      common
      hello
    ];
    selfhost.monitoring.enable = true;
  };

  testScript = ''
    machine.wait_for_unit("hello-backend.service")
    machine.wait_for_unit("prometheus.service")
    machine.wait_for_unit("prometheus-blackbox-exporter.service")
    machine.wait_until_succeeds("curl -sf localhost:9090/-/ready", timeout=60)

    # The generated healthcheck job probes the backend through blackbox, and Prometheus records it up.
    machine.wait_until_succeeds(
        "curl -s 'localhost:9090/api/v1/query?query=probe_success%7Bjob%3D%22healthcheck-http_2xx%22%7D'"
        " | grep -q '\"1\"\\]'",
        timeout=180,
    )
  '';
}
