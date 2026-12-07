# Forward-auth: tinyauth challenges an unauthenticated request to a gated route, which never reaches the
# backend. Needs the real auth stack: Pocket-ID provisions tinyauth's client, Traefik carries the middleware.
{
  pkgs,
  common,
  hello,
}:
pkgs.testers.runNixOSTest {
  name = "selfhost-forwardauth";

  nodes.machine = {
    imports = [
      common
      hello
    ];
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
      auth.forwardAuth.tinyauth.enable = true;
      ingress = {
        traefik.enable = true;
        acme = {
          email = "acme@test.local";
          dns01.provider = "cloudflare";
          dns01.credentialsEnvFile = toString (pkgs.writeText "acme-env" "CF_DNS_API_TOKEN=dummy\n");
        };
      };
      # Gate the hello backend at the edge.
      services.hello.access.model = "forwardAuth";
    };
  };

  testScript = ''
    machine.wait_for_unit("pocket-id.service")
    machine.wait_for_unit("tinyauth.service")
    machine.wait_for_unit("traefik.service")
    machine.wait_for_unit("hello-backend.service")
    machine.wait_for_open_port(443)
    machine.wait_for_open_port(3000)   # tinyauth: until it listens, Traefik answers 500 without asking it

    url = "--resolve hello.test.local:443:127.0.0.1 https://hello.test.local/"

    # Unauthenticated: Traefik asks tinyauth, which refuses, and the request never reaches hello. In the VM the
    # client sees a 500 rather than the login redirect, so tinyauth's own 401 is what proves the gate.
    status = machine.wait_until_succeeds(
        "curl -sk -o /dev/null -w '%{http_code}' " + url, timeout=60
    ).strip()
    assert status != "200", f"forwardAuth did not gate the route (got {status})"
    assert "path=/api/auth/traefik status=401" in machine.succeed("journalctl -u tinyauth")
    machine.fail("curl -sk " + url + " | grep 'hello from selfhost' >/dev/null")
  '';
}
