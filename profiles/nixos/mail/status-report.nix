{ config, lib, pkgs, relativeRepo, ... }:
let
  cfg = config.local.mail.statusReport;

  mailLane = pkgs.writeShellApplication {
    name = "mail-lane";
    runtimeInputs = [
      pkgs.python3
      pkgs.coreutils
      pkgs.systemd
      pkgs.git
    ];
    text = ''
      exec python3 ${./mail-lane.py} "$@"
    '';
  };

  secretAlertMail = pkgs.writeShellApplication {
    name = "secret-alert-mail";
    runtimeInputs = [
      pkgs.python3
      pkgs.coreutils
    ];
    text = ''
      exec python3 ${relativeRepo.sourcePath "nixos/virtual-machine/nixos-shell-vm/s-agents/secret-alert-mail.py"} "$@"
    '';
  };

  checksFile = pkgs.writeText "mail-status-report-checks.json" (
    builtins.toJSON { checks = cfg.checks; }
  );
in
{
  options.local.mail.statusReport = {
    enable = lib.mkEnableOption "per-machine status report mail from the host's own mailbox to the issue inbox";

    context = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = "Context/host label included in status update mails and subjects.";
    };

    accountSecretFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/mail-account-${config.networking.hostName}.yaml";
      description = "SOPS file holding this host's own mail account env.";
    };

    mailboxSecretFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/mailbox-011.yaml";
      description = "SOPS mailbox env file used to resolve domain and the issue mailbox recipient.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/mail-status-report";
      description = "State directory for cooldown state and audit records.";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = "How often the per-machine status checks run.";
    };

    cooldownSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 21600;
      description = "Minimum seconds between repeated status mails for the same failing check.";
    };

    alertCommand = lib.mkOption {
      type = lib.types.str;
      default = "/run/current-system/sw/bin/secret-alert-mail";
      description = "Notification helper that delivers status updates from runtime SOPS credentials.";
    };

    checks = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [
        {
          id = "failed-systemd-units";
          kind = "command_output_empty";
          command = [ "systemctl" "--failed" "--no-legend" "--plain" ];
          timeout = 30;
        }
      ];
      description = "Declarative status checks run by this machine.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ mailLane secretAlertMail ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 root root -"
    ];

    sops.secrets."mail-status-account-env" = {
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/mail-status-account-env";
      sopsFile = cfg.accountSecretFile;
      key = "mail/account/env";
    };

    sops.secrets."mail-status-mailbox-env" = {
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/mail-status-mailbox-env";
      sopsFile = cfg.mailboxSecretFile;
      key = "mailbox/env";
    };

    systemd.services.mail-status-report = {
      description = "Mail this machine's status update from its own mailbox to the issue inbox";
      after = [ "network-online.target" "sops-nix.service" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ cfg.stateDir ];
      path = [
        pkgs.python3
        pkgs.coreutils
        pkgs.systemd
        pkgs.git
      ];
      environment = {
        HOME = "/root";
        MAIL_LANE_STATE_DIR = cfg.stateDir;
        MAIL_LANE_MAILBOX_ENV = "/run/secrets/mail-status-mailbox-env";
        MAIL_LANE_ALERT_CMD = cfg.alertCommand;
        MAIL_LANE_INFRA_ALERT_COOLDOWN_SECONDS = toString cfg.cooldownSeconds;
        MAIL_LANE_CONTEXT = cfg.context;
        MAIL_LANE_RECIPIENT_MODE = "issue-mailbox";
        SECRET_ALERT_ACCOUNT_ENV = "/run/secrets/mail-status-account-env";
        SECRET_ALERT_MAILBOX_ENV = "/run/secrets/mail-status-mailbox-env";
      };
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        Group = "root";
        WorkingDirectory = cfg.stateDir;
        TimeoutStartSec = "300";
        Nice = 10;
      };
      script = ''
        export PATH="/run/current-system/sw/bin:${lib.makeBinPath [ pkgs.python3 pkgs.systemd pkgs.git ]}:$PATH"
        exec ${mailLane}/bin/mail-lane infra-check --checks-file ${checksFile}
      '';
    };

    systemd.timers.mail-status-report = {
      description = "Periodic per-machine status report mail";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
        Persistent = true;
      };
    };
  };

}
