{
  lib,
  config,
  options,
  pkgs,
  ...
}:
let
  notifyCfg = config.selfhost.notify;
  sendNotification = "${notifyCfg.package}/bin/send-notification";

  tasksWithNotify = lib.filterAttrs (
    _: task: task.integrations.notify.enable && task.systemdServices != [ ]
  ) config.selfhost.tasks;

  # OnFailure, so it fires once systemd gives up rather than per attempt; `%n` names the unit in the message.
  notifierUnit = taskName: "homelab-notify-failure-${taskName}@";

  mkNotifier =
    taskName: task:
    let
      inherit (task.integrations.notify) titlePrefix;
      title = lib.optionalString (titlePrefix != "") "${titlePrefix}: " + "Task Failed";
    in
    lib.nameValuePair (notifierUnit taskName) {
      description = "Notify that %i failed";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = ''
          ${sendNotification} --topic ${lib.escapeShellArg task.integrations.notify.failureTopic} \
            --title ${lib.escapeShellArg title} --message "%i failed" --priority high --tags x
        '';
        LoadCredential = [ "notify-token:${task.integrations.notify.tokenFile}" ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
      };
      environment = {
        NOTIFY_URL = notifyCfg.url;
        NOTIFY_TOKEN_FILE = "%d/notify-token";
      };
    };

  mkFailureOverrides =
    taskName: task:
    lib.listToAttrs (
      map (svc: lib.nameValuePair svc { onFailure = [ "${notifierUnit taskName}%n.service" ]; }) task.systemdServices
    );

in
{
  options.selfhost.notify = {
    active = lib.mkOption {
      type = lib.types.bool;
      readOnly = true;
      default = options.selfhost.notify.url.isDefined;
      defaultText = lib.literalMD "true once a provider defines `url`";
      description = "Whether a notify provider is active. Compose service defaults against this.";
    };

    topics = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.public = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Whether the topic can be *read* without authentication (grants `everyone ro`). Who can send is `anonymousPublish`.";
          };
          options.anonymousPublish = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Whether anyone can publish to the topic without a token (grants `everyone wo`, or `rw` with `public`).";
          };
        }
      );
      default = { };
      description = "Notification topics and their visibility. Naming them is the consumer's: no framework subsystem registers or defaults one, so a topic cannot outlive the publisher a default pointed at.";
    };

    defaultTopic = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum (lib.attrNames config.selfhost.notify.topics));
      default = null;
      description = "Topic a publisher falls back to when it names none. This is the consumer's own default, not the framework's, so it creates no topic nobody asked for; what it changes is whether forgetting to route something means silence or means hearing about it on one known topic.";
    };

    url = lib.mkOption {
      type = lib.types.str;
      description = "Base URL of the notification endpoint, set by the active notify provider and consumed by send-notification (NOTIFY_URL). Left undefined until one is, which is what `active` reads.";
    };

    provisioningUnit = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Systemd unit of the active provider that provisions publisher tokens; consumers that read a token via LoadCredential order `after` it. null = no provider, or a provider with no provisioning step.";
    };

    # The seam backup and failure hooks share; producers with their own notifiers (Alertmanager, *arr) stay native.
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.selfhost.send-notification;
      defaultText = lib.literalExpression "pkgs.selfhost.send-notification";
      description = "send-notification implementation. Contract: `send-notification --topic <t> --message <m> [--title <T>] [--priority <p>] [--tags <x>]`, reading NOTIFY_URL and NOTIFY_TOKEN_FILE from the env.";
    };
  };

  config = {
    assertions =
      let
        missingTopic = lib.filterAttrs (_: x: x.integrations.notify.enable && x.integrations.notify.topic == null);
        names = lib.attrNames (missingTopic config.selfhost.services) ++ lib.attrNames (missingTopic config.selfhost.tasks);
      in
      [
        {
          assertion = names == [ ];
          message = "integrations.notify.enable is set without a topic for: ${lib.concatStringsSep ", " names}. Set integrations.notify.topic.";
        }
      ];

    # Tasks only: their failure hook is the framework's, so no topic means a failure reports to nobody.
    warnings =
      let
        unwired = lib.attrNames (
          lib.filterAttrs (_: t: t.integrations.notify.topic == null && t.systemdServices != [ ]) config.selfhost.tasks
        );
      in
      lib.optional (config.selfhost.notify.active && unwired != [ ])
        "No notify topic, so a failure of these reports to nobody: ${lib.concatStringsSep ", " unwired}. Set tasks.<name>.integrations.notify.topic, or ignore if they should stay quiet.";

    systemd.services = lib.mkMerge (
      lib.attrValues (lib.mapAttrs mkFailureOverrides tasksWithNotify) ++ [ (lib.mapAttrs' mkNotifier tasksWithNotify) ]
    );
  };
}
