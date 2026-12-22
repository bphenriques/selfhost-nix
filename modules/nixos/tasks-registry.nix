{ lib, config, ... }:
let
  cfg = config.selfhost;

  baseTaskModule =
    { name, ... }:
    {
      options = {
        systemdServices = lib.mkOption {
          type = lib.types.coercedTo lib.types.str (s: [ s ]) (lib.types.listOf lib.types.str);
          default = [ name ];
          defaultText = lib.literalMD "`<name>`";
          description = "Systemd units this task owns; selfhost concerns attach to them (storage automount guards, failure notifications). Names are trusted, not checked.";
        };

        # Extends schemas/notify.nix with what only a framework-reported failure needs.
        integrations.notify = lib.mkOption {
          type = lib.types.submodule (
            { config, ... }:
            {
              options = {
                # Topic is all a subscriber can mute, so split by urgency rather than by subsystem.
                failureTopic = lib.mkOption {
                  type = lib.types.nullOr (lib.types.enum (lib.attrNames cfg.notify.topics));
                  default = config.topic;
                  defaultText = lib.literalMD "`topic`";
                  description = "Topic for task-failure notifications. Defaults to `topic`; point it somewhere louder to separate failures from routine summaries. The publisher is granted write on both.";
                };

                titlePrefix = lib.mkOption {
                  type = lib.types.str;
                  default = "";
                  description = "Prepended to failure-notification titles as `<prefix>: `. Set it when several hosts publish to one topic, where the unit name alone does not say which host failed.";
                };
              };
            }
          );
        };
      };
    };
in
{
  options.selfhost.tasks = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submoduleWith {
        specialArgs = {
          selfhostCfg = cfg;
          # A task's failure hook is the framework's, so notify.defaultTopic applies (unlike services).
          notifyDefaultTopic = cfg.notify.defaultTopic;
        };
        modules = [
          baseTaskModule
          ./schemas/notify.nix
          ./schemas/storage.nix
        ];
      }
    );
    default = { };
    description = "Registry of externally-defined systemd units that opt into selfhost concerns (notify, storage).";
  };
}
