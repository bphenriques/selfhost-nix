# The OIDC chain booted: only a boot proves the env renders before Open WebUI reads it, which fails silently.
{ pkgs, common, ... }:
pkgs.testers.runNixOSTest {
  name = "selfhost-open-webui";

  nodes.machine = {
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
      apps.open-webui.enable = true;
    };
  };

  testScript = ''
    machine.wait_for_unit("pocket-id.service")
    machine.wait_for_unit("pocket-id-provision-client-open-webui.service")
    machine.wait_for_unit("homelab-runtime-template-open-webui.env.service")
    machine.wait_for_unit("open-webui.service")

    # The template carries the id Pocket-ID actually minted, not the placeholder it was written with.
    rendered = machine.succeed("cat /run/homelab-secrets/templates/open-webui.env")
    assert "PLACEHOLDER" not in rendered, f"template rendered unsubstituted: {rendered}"

    client_id = machine.succeed("cat /var/lib/homelab-oidc/open-webui/id").strip()
    assert f"OAUTH_CLIENT_ID={client_id}" in rendered, f"rendered id does not match the provisioned client: {rendered}"
    assert client_id != "", "no client id was provisioned"

    # The secret never reaches the world-readable store.
    secret = machine.succeed("cat /var/lib/homelab-oidc/open-webui/secret").strip()
    machine.fail(f"grep -rqF -- '{secret}' /nix/store")

    # The app is serving, which means it parsed the environment it was handed.
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8093/health", timeout=180)

    # Images in a reply load only from the app itself, so a model cannot leak data through an image URL.
    machine.succeed("curl -fsS -o /dev/null -D - http://127.0.0.1:8093/ | grep -qi \"^content-security-policy: img-src 'self' data: blob:\"")
  '';
}
