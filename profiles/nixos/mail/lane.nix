{ config, lib, pkgs, ... }:
let
  cfg = config.local.mail.lane;

  mailLane = pkgs.writeShellApplication {
    name = "mail-lane";
    runtimeInputs = [
      pkgs.python3
      pkgs.coreutils
      pkgs.systemd
      pkgs.git
      pkgs.openssh
    ];
    text = ''
      exec python3 ${./mail-lane.py} "$@"
    '';
  };

  infraChecksFile = pkgs.writeText "mail-lane-infra-checks.json" (
    builtins.toJSON { checks = cfg.infraChecks; }
  );

  commonEnvironment = {
    HOME = "/home/deadbeef";
    MAIL_LANE_STATE_DIR = cfg.stateDir;
    MAIL_LANE_MAILBOX_ENV = cfg.mailboxEnvPath;
    MAIL_LANE_ISSUE_ACCOUNT_ENV = cfg.issueAccountEnvPath;
    MAIL_LANE_INFRA_ACCOUNT_ENV = cfg.infraAccountEnvPath;
    MAIL_LANE_ALERT_CMD = cfg.alertCommand;
    MAIL_LANE_ISSUE_ALERT_AFTER_HOURS = toString cfg.issueAlertAfterHours;
    MAIL_LANE_ISSUE_ALERT_COOLDOWN_HOURS = toString cfg.issueAlertCooldownHours;
    MAIL_LANE_INFRA_ALERT_COOLDOWN_SECONDS = toString cfg.infraAlertCooldownSeconds;
  };

  serviceBase = {
    after = [ "network-online.target" "sops-nix.service" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [ cfg.stateDir ];
    path = [
      pkgs.python3
      pkgs.coreutils
      pkgs.systemd
      pkgs.git
      pkgs.openssh
    ];
    environment = commonEnvironment;
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = cfg.stateDir;
      TimeoutStartSec = "300";
      Nice = 10;
    };
  };

  mkTimer = description: onBootSec: interval: {
    inherit description;
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = onBootSec;
      OnUnitActiveSec = interval;
      Persistent = true;
    };
  };
in
{
  options.local.mail.lane = {
    enable = lib.mkEnableOption "SOPS-backed operator issue mailbox and infra health alert lane";

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/agent-queue";
      description = "Persistent state directory for the issue ledger, audit and infra check state.";
    };

    mailboxEnvPath = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/mail-lane-mailbox-env";
      description = "Runtime env file for the hosted mailbox set used by the lane.";
    };

    issueAccountEnvPath = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/mail-lane-issue-account-env";
      description = "Runtime env file for the dedicated inbound issue mailbox account.";
    };

    infraAccountEnvPath = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/mail-lane-infra-account-env";
      description = "Runtime env file for the infra alert recipient account.";
    };

    alertCommand = lib.mkOption {
      type = lib.types.str;
      default = "/run/current-system/sw/bin/secret-alert-mail";
      description = "Notification helper that delivers operator and infra alert mail from runtime SOPS credentials.";
    };

    issueSyncInterval = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = "How often the inbound issue mailbox is analyzed.";
    };

    agingInterval = lib.mkOption {
      type = lib.types.str;
      default = "30min";
      description = "How often queued P-issues are checked for 24h aging.";
    };

    infraInterval = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      description = "How often declarative infrastructure checks run.";
    };

    issueAlertAfterHours = lib.mkOption {
      type = lib.types.numbers.positive;
      default = 24;
      description = "Hours a queued/unaccepted P-issue may wait without progress before alerting.";
    };

    issueAlertCooldownHours = lib.mkOption {
      type = lib.types.numbers.positive;
      default = 24;
      description = "Minimum hours between repeated aging alerts for the same P-issue.";
    };

    infraAlertCooldownSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 21600;
      description = "Minimum seconds between repeated alerts for the same failing infra check.";
    };

    infraChecks = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [
        {
          id = "p0-queue-paused";
          kind = "file_absent";
          path = "/run/agent-queue/PAUSE";
        }
        {
          id = "failed-systemd-units";
          kind = "command_output_empty";
          command = [ "systemctl" "--failed" "--no-legend" "--plain" ];
          timeout = 30;
        }
      ];
      description = "Declarative infrastructure health checks run by mail-lane infra-check.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ mailLane ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 deadbeef users -"
    ];

    systemd.services.mail-lane-issue-sync = serviceBase // {
      description = "Analyze inbound issue mail into the P-issues ledger";
      script = "exec ${mailLane}/bin/mail-lane sync-issues";
    };

    systemd.timers.mail-lane-issue-sync = mkTimer
      "Periodic inbound issue-mail analysis"
      "3min"
      cfg.issueSyncInterval;

    systemd.services.mail-lane-aging = serviceBase // {
      description = "Alert on queued P-issues without progress past the aging threshold";
      script = "exec ${mailLane}/bin/mail-lane aging";
    };

    systemd.timers.mail-lane-aging = mkTimer
      "Periodic P-issue aging alert check"
      "5min"
      cfg.agingInterval;

    systemd.services.mail-lane-infra = serviceBase // {
      description = "Run declarative critical infrastructure checks and alert on failures";
      script = "exec ${mailLane}/bin/mail-lane infra-check --checks-file ${infraChecksFile}";
    };

    systemd.timers.mail-lane-infra = mkTimer
      "Periodic critical infrastructure health check"
      "2min"
      cfg.infraInterval;
  };
}
