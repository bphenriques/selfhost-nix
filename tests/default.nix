# VM integration tests (nixosTest), exposed as flake checks.
{
  pkgs,
  self,
  nixpkgs,
}:
let
  # nixosTest runs nixpkgs read-only, so the overlay and allowUnfree are applied here rather than by a node.
  pkgs' =
    (import nixpkgs {
      inherit (pkgs.stdenv.hostPlatform) system;
      config.allowUnfree = true;
    }).extend
      self.overlays.default;

  # Minimal valid selfhost base shared by every test (framework + one required admin user).
  common =
    { config, ... }:
    {
      imports = [ "${self}/modules/nixos" ];
      selfhost = {
        ingress.domain = "test.local";
        users.admin = {
          email = "admin@test.local";
          firstName = "Ada";
          lastName = "Admin";
          groups = [ config.selfhost.groups.admin ];
          auth.oidc.enable = false;
        };
      };
    };

  # A hello-world backend registered as a service, reused by the forward-auth, monitoring and shares tests.
  hello =
    { lib, pkgs, ... }:
    let
      root = pkgs.writeTextDir "index.html" "hello from selfhost\n";
      # `python -m http.server` answers HTTP/1.0, which the blackbox http_2xx module rejects; force 1.1.
      server = pkgs.writeText "hello-server.py" ''
        import http.server, functools
        http.server.SimpleHTTPRequestHandler.protocol_version = "HTTP/1.1"
        handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory="${root}")
        http.server.ThreadingHTTPServer(("0.0.0.0", 8080), handler).serve_forever()
      '';
    in
    {
      selfhost.services.hello = {
        displayName = "Hello world";
        port = 8080;
        access.model = lib.mkDefault "open"; # tests that gate it override
      };
      systemd.services.hello-backend = {
        description = "Hello-world backend";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 ${server}";
          DynamicUser = true;
        };
      };
    };

  runTest =
    path:
    import path {
      pkgs = pkgs';
      inherit common hello;
    };

  # Eval-only helper: instantiate the framework + one admin plus the test's module, and hand back `config`
  # for pure-derivation checks (no VM boot). Mirrors `common` for the eval tests.
  evalConfig =
    module:
    (nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        self.nixosModules.default
        {
          boot.isContainer = true;
          system.stateVersion = "25.11";
          nixpkgs.config.allowUnfree = true;
          selfhost = {
            ingress.domain = nixpkgs.lib.mkDefault "test.local";
            users.admin = {
              email = "admin@test.local";
              firstName = "Ada";
              lastName = "Admin";
              groups = [ "admin" ];
              auth.oidc.enable = false;
            };
          };
        }
        module
      ];
    }).config;

  # Plain nixpkgs with no framework, for checks that compare against what upstream does on its own.
  bareConfig =
    module:
    (nixpkgs.lib.nixosSystem {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        {
          boot.isContainer = true;
          system.stateVersion = "25.11";
          nixpkgs.config.allowUnfree = true;
        }
        module
      ];
    }).config;

  runEval = path: import path { inherit pkgs evalConfig; };
in
{
  vm-ntfy = runTest ./ntfy.nix;
  vm-runtime-secrets = runTest ./runtime-secrets.nix;
  vm-monitoring = runTest ./monitoring.nix;
  vm-filebrowser-quantum = runTest ./filebrowser-quantum.nix;
  vm-filebrowser-quantum-selfhost = runTest ./filebrowser-quantum-selfhost.nix;
  vm-coturn = runTest ./coturn.nix;
  vm-couchdb = runTest ./couchdb.nix;
  vm-radicale = runTest ./radicale.nix;
  vm-romm = runTest ./romm.nix;
  vm-loopback-binds = runTest ./loopback-binds.nix;
  vm-gitea = runTest ./gitea.nix;
  vm-forwardauth = runTest ./forwardauth.nix;
  vm-forwardauth-headers = runTest ./forwardauth-headers.nix;
  vm-runtime-templates = runTest ./runtime-templates.nix;
  vm-oidc-provision = runTest ./oidc-provision.nix;
  vm-backup = runTest ./backup.nix;
  vm-miniflux = runTest ./miniflux.nix;
  vm-arr = runTest ./arr-vm.nix;
  vm-bazarr = runTest ./bazarr.nix;
  vm-cleanuparr = runTest ./cleanuparr.nix;
  vm-immich = runTest ./immich.nix;
  vm-paperless = runTest ./paperless.nix;
  vm-jellyfin = runTest ./jellyfin.nix;
  vm-kavita = runTest ./kavita.nix;
  vm-seerr = runTest ./seerr.nix;
  vm-shares = runTest ./shares-vm.nix;

  # Eval-only: pure framework derivations/assignments against the live framework (no VM boot).
  cross-service-eval = runEval ./cross-service.nix;
}
# One `app-<name>-eval` per first-party app, so a broken app names itself.
// import ./apps.nix { inherit pkgs evalConfig; }
# One `docs-<file>-eval` per page with examples, so a stale example names its page.
// import ./docs-examples.nix { inherit pkgs evalConfig; }
// {
  vm-wireguard = runTest ./wireguard-vm.nix;
  wireguard-eval = runEval ./wireguard.nix;
  homepage-eval = runEval ./homepage.nix;
  arr-eval = runEval ./arr.nix;
  smb-eval = runEval ./smb.nix;
  shares-eval = runEval ./shares.nix;
  ports-eval = runEval ./ports.nix;
  entry-defaults-eval = runEval ./entry-defaults.nix;
  ingress-eval = runEval ./ingress.nix;
  service-accounts-eval = runEval ./service-accounts.nix;
  upstream-defaults-eval = import ./upstream-defaults.nix { inherit pkgs evalConfig bareConfig; };
  listening-ports-eval = runEval ./listening-ports.nix;
  oidc-rotation-eval = runEval ./oidc-rotation.nix;
  filebrowser-quantum-oidc-eval = runEval ./filebrowser-quantum-oidc.nix;
  paperless-eval = runEval ./paperless-eval.nix;
  kavita-eval = runEval ./kavita-eval.nix;
  seerr-eval = runEval ./seerr-eval.nix;
  release-eval = runEval ./release.nix;
  backup-enable-eval = runEval ./backup-enable.nix;
  api-contract-check = import ./api-contract-check.nix { pkgs = pkgs'; };
}
