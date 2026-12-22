{ lib, config, ... }:
let
  cfg = config.selfhost;
  selfhostLib = import ./lib.nix { inherit lib; };

  knownGroups = selfhostLib.knownGroups cfg;

  # A container's unit is named for its backend, not the service, so the default follows suit.
  ociContainers = config.virtualisation.oci-containers.containers or { };
  ociBackend = config.virtualisation.oci-containers.backend or "podman";

  baseServiceModule =
    {
      name,
      config,
      options,
      ...
    }:
    {
      # No ingress route means no link to render, so default to no dashboard tile.
      config.integrations.homepage.enable = lib.mkDefault config.ingress.enable;

      # A `forwardAuth` service authenticates nobody itself, so it stays unrouted until a gateway exists.
      config.ingress.enable = lib.mkDefault (
        (config.backend != null || options.port.isDefined)
        && (config.access.model != "forwardAuth" || cfg.auth.forwardAuth.active)
      );

      # Nobody connects to an entry with no HTTP backend, so the framework manages no login for it.
      config.access.model = lib.mkIf (config.backend == null && !options.port.isDefined) (lib.mkDefault "native");

      # Probe only owned sockets: a borrowed one would raise a second alert for the same outage.
      config.integrations.monitoring.healthcheck = lib.mkDefault config.ownsBackend;

      # `backend` first so a borrowed entry short-circuits: it has no port definition of its own.
      config.ownsBackend = config.backend == null && options.port.isDefined;
      config.port = lib.mkIf (config.backend != null) cfg.services.${config.backend}.port;

      options = {
        # Routing (backend)
        backend = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "radicale";
          description = "Another entry whose backend this one routes to, for a second hostname onto one process. Null means it owns its backend.";
        };

        ownsBackend = lib.mkOption {
          type = lib.types.bool;
          readOnly = true;
          defaultText = lib.literalMD "true when `port` is set and `backend` is not";
          description = "Whether this entry's `host:port` is a socket it actually listens on (read-only).";
        };

        host = lib.mkOption {
          type = lib.types.str;
          default = if config.backend == null then "127.0.0.1" else cfg.services.${config.backend}.host;
          defaultText = lib.literalMD "`127.0.0.1`, or the `backend` entry's host";
          description = "Hostname or IP where the service listens (local or remote)";
        };

        port = lib.mkOption {
          type = lib.types.port;
          # No default: `isDefined` is the no-HTTP-backend signal, so a borrowed port is defined below instead.
          description = "Port the service listens on. Leave unset for a service with no HTTP backend (a UDP daemon, say).";
        };

        scheme = lib.mkOption {
          type = lib.types.enum [
            "http"
            "https"
          ];
          default = if config.backend == null then "http" else cfg.services.${config.backend}.scheme;
          defaultText = lib.literalMD "`http`, or the `backend` entry's scheme";
          description = "URL scheme for backend connection";
        };

        url = lib.mkOption {
          type = lib.types.str;
          default = "${config.scheme}://${config.host}:${toString config.port}";
          defaultText = lib.literalMD "`<scheme>://<host>:<port>`";
          description = "Full URL for proxying (derived from scheme, host and port)";
        };

        healthcheck.path = lib.mkOption {
          type = lib.types.str;
          default = "/";
          description = "Path for health checks (used by monitoring and homepage)";
        };

        healthcheck.url = lib.mkOption {
          type = lib.types.str;
          default = "${config.url}${config.healthcheck.path}";
          defaultText = lib.literalMD "`<url><healthcheck.path>`";
          readOnly = true;
          description = "Full health check URL (derived from url and healthcheck path)";
        };

        healthcheck.probeModule = lib.mkOption {
          type = lib.types.enum [
            "http_2xx"
            "http_any"
          ];
          default = "http_2xx";
          description = "Blackbox exporter module for health probes. Use http_any for services that require authentication on all endpoints.";
        };

        systemdServices = lib.mkOption {
          type = lib.types.coercedTo lib.types.str (s: [ s ]) (lib.types.listOf lib.types.str);
          default =
            if config.backend != null then
              cfg.services.${config.backend}.systemdServices
            else if ociContainers ? ${name} then
              [ "${ociBackend}-${name}" ]
            else
              [ name ];
          defaultText = lib.literalMD "the `backend` entry's units, else the matching OCI container's unit, else `<name>`";
          description = "Systemd units this service owns, which concerns attach to. Names are not checked, so set this when they differ from the service.";
        };

        access.model = lib.mkOption {
          type = lib.types.enum [
            "oidc"
            "forwardAuth"
            "native"
            "open"
          ];
          description = "Who authenticates its users: `oidc`, `forwardAuth`, `native` or `open` (`forwardAuth` is routed only while a forward-auth provider is active). Required for an entry with a port.";
        };

        # Access control policy (consumed by whichever auth mechanism is active). Empty = any authenticated user.
        access.allowedGroups = lib.mkOption {
          type = lib.types.listOf (lib.types.enum knownGroups);
          default = [ ];
          description = "Groups authorized to access this service (canonical groups or any a user is in). Empty means unrestricted (any authenticated user).";
        };

        # Pre-backup hook (consumed by backup.nix)
        backup = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = config.backup.package != null;
            defaultText = lib.literalExpression "backup.package != null";
            description = "Whether a backup target runs this service's hook; false leaves the app out of backups.";
          };

          package = lib.mkOption {
            type = lib.types.nullOr lib.types.package;
            default = null;
            description = "Package providing backup script. Use writeShellApplication with runtimeInputs for dependencies. OUTPUT_DIR is provided as an environment variable pointing to a fresh, empty directory for the hook's output.";
          };

          after = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Systemd services this backup hook requires and orders after.";
          };

        };

      };
    };
in
{
  options.selfhost = {
    services = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submoduleWith {
          specialArgs = {
            selfhostCfg = cfg;
            # No fallback topic: a service sends only its own domain events, unlike tasks.
            notifyDefaultTopic = null;
          };
          modules = [
            ./schemas/metadata.nix
            baseServiceModule
            ./schemas/ingress
            ./schemas/ingress/traefik.nix
            ./schemas/oidc.nix
            ./schemas/storage.nix
            ./schemas/homepage.nix
            ./schemas/notify.nix
            ./schemas/monitoring.nix
            ./schemas/extra.nix
          ];
        }
      );
      default = { };
      description = "Registry of selfhost services: routing, metadata, and integrations (HTTP ingress optional via ingress.enable).";
    };

    external = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule [
          ./schemas/metadata.nix
          ./schemas/homepage.nix
          {
            options.url = lib.mkOption {
              type = lib.types.str;
              description = "Direct URL to the external service";
            };

            # External entries exist solely to appear on the dashboard.
            config.integrations.homepage.enable = lib.mkDefault true;
          }
        ]
      );
      default = { };
      description = "External services not managed by this host (shown on homepage dashboard via integrations.homepage)";
    };

    # Modules append their listening sockets here; the assertion below checks the set for collisions.
    internal.listeningPorts = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              description = "Owner identifier, shown in collision messages.";
            };
            host = lib.mkOption {
              type = lib.types.str;
              default = "127.0.0.1";
              description = "Listen address.";
            };
            port = lib.mkOption {
              type = lib.types.port;
              description = "Listen port.";
            };
            protocol = lib.mkOption {
              type = lib.types.enum [
                "tcp"
                "udp"
              ];
              default = "tcp";
              description = "Transport the socket binds; only sockets sharing one can collide.";
            };
          };
        }
      );
      default = [ ];
      internal = true;
      description = "Local listening sockets registered across the framework; asserted collision-free.";
    };

  };

  # Ungated: each assertion is vacuously true on a host that registered nothing.
  config = {
    # Only sockets bound on this host can collide (not remote targets, borrowed backends or entries without HTTP).
    selfhost.internal.listeningPorts = map (s: {
      name = "service/${s.name}";
      inherit (s) host port;
    }) (lib.filter (s: s.ownsBackend && selfhostLib.bindsLocally s.host) (lib.attrValues cfg.services));

    assertions =
      let
        allServices = lib.attrValues cfg.services;

        # Public hosts must be unique across ingress-enabled services.
        dupHosts = lib.attrNames (selfhostLib.collisions (builtins.groupBy lib.id cfg.ingress.hosts));

        # Same port and transport collide when the addresses match or either side binds a wildcard.
        portCollisions =
          let
            conflicting =
              group:
              let
                hosts = map (e: selfhostLib.normalizeHost e.host) group;
              in
              lib.length group > 1 && (lib.any selfhostLib.isWildcard hosts || lib.length (lib.unique hosts) != lib.length hosts);
          in
          lib.filterAttrs (_: conflicting) (builtins.groupBy (e: "${e.protocol}/${toString e.port}") cfg.internal.listeningPorts);

        oidcServices = lib.filter (s: s.access.model == "oidc") allServices;

        danglingBackends = lib.filter (
          s: s.backend != null && (s.backend == s.name || !(cfg.services ? ${s.backend}))
        ) allServices;

        names = lib.concatMapStringsSep ", " (x: x.name);
      in
      [
        {
          assertion = danglingBackends == [ ];
          message = "Services set access to another entry's backend that is not registered (or is themselves): ${
            lib.concatMapStringsSep ", " (s: "${s.name} -> ${s.backend}") danglingBackends
          }";
        }
        {
          assertion = dupHosts == [ ];
          message = "Service public hosts must be unique. Conflicting: ${lib.concatStringsSep ", " dupHosts}";
        }
        {
          # Without a provider nothing provisions the client, so the service would authenticate nobody while claiming SSO.
          assertion = oidcServices == [ ] || cfg.auth.oidc.active;
          message = "Services set access.model = \"oidc\" but no OIDC provider is active (enable one, e.g. selfhost.auth.oidc.pocket-id.enable): ${names oidcServices}";
        }
        {
          assertion = portCollisions == { };
          message = "Listening port collisions: ${
            lib.concatStringsSep "; " (lib.mapAttrsToList (socket: group: "${socket} ← ${names group}") portCollisions)
          }";
        }
      ];

    # Only `oidc` and `forwardAuth` can enforce groups, so the others get a warning rather than a failure.
    warnings =
      let
        unenforced = lib.filter (
          s:
          s.access.allowedGroups != [ ]
          && !(lib.elem s.access.model [
            "oidc"
            "forwardAuth"
          ])
        ) (lib.attrValues cfg.services);
      in
      lib.optional (unenforced != [ ])
        "Services set access.allowedGroups under an access.model the framework does not enforce, so the groups do nothing. Either set access.model to oidc/forwardAuth, or drop the groups and let the service decide: ${
          lib.concatMapStringsSep ", " (s: "${s.name} (${s.access.model})") unenforced
        }";
  };
}
