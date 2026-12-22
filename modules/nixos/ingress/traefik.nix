{
  lib,
  config,
  options,
  ...
}:
let
  cfg = config.selfhost;
  ingressCfg = cfg.ingress;

  edgePorts = [
    80
    443
  ];

  mkRouterConfig = service: host: {
    rule = "Host(`${host}`)";
    entryPoints = [ "websecure" ];
    service = "${service.name}-svc";
    middlewares =
      lib.optionals (service.access.model == "forwardAuth") [ "forwardAuth" ] ++ lib.attrNames service.traefik.middlewares;
  };

  mkTraefikRoute = service: {
    http = {
      routers."${service.name}" = mkRouterConfig service service.publicHost;
      services."${service.name}-svc".loadBalancer.servers = [ { inherit (service) url; } ];
    }
    # Traefik's file provider rejects an empty `middlewares: {}`, so only emit it when non-empty.
    // lib.optionalAttrs (service.traefik.middlewares != { }) {
      inherit (service.traefik) middlewares;
    };
  };
in
{
  options.selfhost.ingress.traefik = {
    enable = lib.mkEnableOption "Traefik reverse-proxy ingress implementation";

    metricsPort = lib.mkOption {
      type = lib.types.port;
      default = 8082;
      description = "Port for Traefik's Prometheus metrics endpoint (localhost only)";
    };
  };

  config = lib.mkIf cfg.ingress.traefik.enable {
    # Every socket Traefik binds, so the collision check covers the edge too.
    selfhost.internal.listeningPorts = [
      {
        name = "traefik/metrics";
        port = ingressCfg.traefik.metricsPort;
      }
      {
        name = "traefik/web";
        host = "0.0.0.0";
        port = 80;
      }
      {
        name = "traefik/websecure";
        host = "0.0.0.0";
        port = 443;
      }
    ];

    # Gated on the concern: with Prometheus off this renders nowhere, so declare nothing.
    selfhost.monitoring.scopes = lib.mkIf cfg.monitoring.enable {
      traefik.scrapeConfigs = [
        {
          job_name = "traefik";
          scrape_interval = "120s";
          static_configs = [
            {
              targets = [ "127.0.0.1:${toString ingressCfg.traefik.metricsPort}" ];
              labels.instance = config.networking.hostName;
            }
          ];
        }
      ];

      traefik.rules = [
        {
          name = "traefik";
          rules = [
            {
              # Traefik starts renewing at 30 days, so 21 means renewal has already been failing for a week.
              alert = "TraefikCertificateExpiring";
              expr = "traefik_tls_certs_not_after - time() < 86400 * 21";
              "for" = "1h";
              labels.severity = "warning";
              annotations.summary = "TLS certificate for {{ $labels.cn }} expires in {{ $value | humanizeDuration }}";
            }
          ];
        }
      ];
    };

    assertions =
      let
        forwardAuthServices = lib.filter (s: s.access.model == "forwardAuth" && s.ingress.enable) (lib.attrValues cfg.services);
      in
      [
        {
          # The wildcard SANs interpolate the domain, so fail here rather than as a raw coercion error.
          assertion = options.selfhost.ingress.domain.isDefined;
          message = "selfhost.ingress.traefik.enable requires selfhost.ingress.domain, which is unset.";
        }
        {
          # Only reachable through an explicit ingress.enable, since the registry leaves these unrouted without a provider.
          assertion = forwardAuthServices == [ ] || cfg.auth.forwardAuth.active;
          message = "Services set access.model = \"forwardAuth\" and are routed, but no forward-auth provider is active (selfhost.auth.forwardAuth.url is unset): ${
            lib.concatMapStringsSep ", " (s: s.name) forwardAuthServices
          }. Traefik would serve them with no authentication at all.";
        }
      ];

    networking.firewall = lib.mkIf ingressCfg.openFirewall (
      if ingressCfg.allowedInterfaces == [ ] then
        { allowedTCPPorts = edgePorts; }
      else
        {
          interfaces = lib.genAttrs ingressCfg.allowedInterfaces (_: {
            allowedTCPPorts = edgePorts;
          });
        }
    );

    systemd.services.traefik = {
      serviceConfig = {
        # Not upstream environmentFiles: that also turns on envsubst and moves the static config to /run.
        EnvironmentFile = ingressCfg.acme.dns01.credentialsEnvFile;
        Restart = "on-failure";
        RestartSec = "10s";
        RestartMaxDelaySec = "5min";
        RestartSteps = 5;
      };
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
    };

    # No rate limiting: all services are behind WireGuard/LAN, keeping config simple.
    services.traefik = {
      enable = true;
      staticConfigOptions = {
        # Defaults the consumer can override directly on services.traefik.staticConfigOptions.*
        log.level = lib.mkDefault "ERROR";
        entryPoints = {
          web = {
            address = "0.0.0.0:80";
            http.redirections.entryPoint = {
              to = "websecure";
              scheme = "https";
            };
          };

          websecure = {
            address = "0.0.0.0:443";

            # Raise for large uploads; entrypoint-scoped (Traefik has no per-router timeout).
            transport.respondingTimeouts = {
              readTimeout = lib.mkDefault "600s";
              idleTimeout = lib.mkDefault "600s";
            };
            http.tls = {
              certResolver = "default";
              domains = [
                {
                  main = ingressCfg.domain;
                  sans = [ "*.${ingressCfg.domain}" ];
                }
              ];
            };
          };
        };

        entryPoints.metrics.address = "127.0.0.1:${toString ingressCfg.traefik.metricsPort}";
        metrics.prometheus = {
          entryPoint = "metrics";
          addRoutersLabels = lib.mkDefault true;
          addServicesLabels = lib.mkDefault true;
        };

        certificatesResolvers.default.acme = {
          email = ingressCfg.acme.email;
          storage = "${config.services.traefik.dataDir}/acme.json";
          dnsChallenge.provider = ingressCfg.acme.dns01.provider;
        };
      };

      dynamicConfigOptions = lib.pipe (lib.attrValues cfg.services) [
        (lib.filter (s: s.ingress.enable))
        (map mkTraefikRoute)
        (
          routes:
          routes
          ++ lib.optional cfg.auth.forwardAuth.active {
            http.middlewares.forwardAuth.forwardAuth = {
              address = "${cfg.auth.forwardAuth.url}${cfg.auth.forwardAuth.path}";
              # No `trustForwardHeader`: deprecated, and live the moment someone trusts an upstream proxy.
              authResponseHeaders = [
                "Remote-User"
                "Remote-Email"
                "Remote-Groups"
                "Remote-Name"
              ];
            };
          }
        )
        (lib.foldl' lib.recursiveUpdate { })
      ];
    };
  };
}
