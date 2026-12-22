{ lib, selfhostCfg, ... }:
{
  options.integrations.monitoring = {
    enable = lib.mkEnableOption "monitoring for this service" // {
      default = selfhostCfg.monitoring.enable;
      defaultText = lib.literalMD "follows `selfhost.monitoring.enable`";
    };

    healthcheck = lib.mkOption {
      type = lib.types.bool;
      default = true;
      defaultText = lib.literalMD "`ownsBackend`";
      description = "Whether to auto-generate a blackbox healthcheck probe for this service";
    };

    exporters = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Custom Prometheus exporters for this service";
    };

    scrapeConfigs = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Custom Prometheus scrape configurations";
    };

    rules = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Custom Prometheus alert rule groups";
    };

    systemdOverrides = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Systemd service overrides for monitoring-related units";
    };
  };
}
