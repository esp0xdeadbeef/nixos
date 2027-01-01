{ config, lib, pkgs, relativeRepo, ... }:
let
  cfg = config.local.mail.statusDigest;

  mailLane = pkgs.writeShellApplication {
    name = "mail-lane";
    runtimeInputs = [
      pkgs.python3
      pkgs.coreutils
      pkgs.systemd
      pkgs.k3s
      pkgs.bash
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

  runningAdminPod = ''
    pod=$(k3s kubectl -n admin get pods -l app=admin-app --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
    [ -n "$pod" ] || exit 1
  '';

  adminExec = pythonCode: [
    "sh"
    "-c"
    (runningAdminPod
      + "exec k3s kubectl -n admin exec \"$pod\" -c admin-app -- python3 -c ${lib.escapeShellArg pythonCode}")
  ];

  snapshotReader = pkgs.writeShellScriptBin "mail-status-digest-snapshot" ''
    set -euo pipefail
    pod=$(${lib.getExe' pkgs.k3s "k3s"} kubectl -n admin get pods -l app=admin-app --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
    [ -n "$pod" ] || exit 1
    exec ${lib.getExe' pkgs.k3s "k3s"} kubectl -n admin exec "$pod" -c admin-app -- cat /data/status-snapshot.json
  '';

  snapshotCommand = [ "${snapshotReader}/bin/mail-status-digest-snapshot" ];

  probeRecoveryCode = ''
    import sys
    sys.path.insert(0, "/app/src")
    from admin_app import alarms, jobs
    jobs.refresh_selfhosted_app_states()
    jobs.reconcile_provider_states()
    alarms.evaluate_all_once()
    alarms.write_status_snapshot()
  '';

  heartbeatRecoveryCode = ''
    import sys
    sys.path.insert(0, "/app/src")
    from admin_app import alarms, fleet, heartbeat
    fleet.refresh_selfhosted_target_heartbeats()
    fleet.reconcile_selfhosted_states()
    heartbeat.poll_all_once()
    alarms.evaluate_all_once()
    alarms.write_status_snapshot()
  '';

  recoverySteps = [
    {
      id = "control-plane-admin-app";
      category = "control-plane";
      timeout = 150;
      command = [
        "sh"
        "-c"
        "k3s kubectl -n admin rollout restart deploy/admin-app && k3s kubectl -n admin rollout status deploy/admin-app --timeout=90s"
      ];
    }
    {
      id = "probe-reconcile";
      category = "probe";
      timeout = 90;
      command = adminExec probeRecoveryCode;
    }
    {
      id = "health-job-guest-agent-heartbeat";
      category = "heartbeat";
      timeout = 120;
      command = [
        "sh"
        "-c"
        ("systemctl try-restart qemu-guest-agent.service >/dev/null 2>&1 || true\n"
          + lib.escapeShellArgs (adminExec heartbeatRecoveryCode))
      ];
    }
  ];

  recoveryFile = pkgs.writeText "mail-status-digest-recovery.json" (
    builtins.toJSON { steps = cfg.recoverySteps; }
  );
in
{
  options.local.mail.statusDigest = {
    enable = lib.mkEnableOption "admin-app status-snapshot freshness monitor, stale recovery and scoped daily status digest";

    environment = lib.mkOption {
      type = lib.types.str;
      default = "prod";
      description = "Environment label for digests and stale alarms (the snapshot environment field is preferred when present).";
    };

    context = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = "Host/context label used in status-digest subjects and audits.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/mail-status-digest";
      description = "Persistent state directory for stale-alarm dedup and daily-digest dedup.";
    };

    accountSecretFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/mail-account-005.yaml";
      description = "SOPS file with the sender mail account env decryptable by this host.";
    };

    mailboxSecretFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/mailbox-011.yaml";
      description = "SOPS mailbox env holding the operator catchall/domain metadata.";
    };

    recipientsFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/status-digest-recipients.json";
      description = "Runtime recipient allowlist JSON (operator and scoped external project/context recipients); never snapshot plaintext addresses.";
    };

    snapshotCommand = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = snapshotCommand;
      description = "Read-only command that prints the admin-app status-snapshot.json from the real producer.";
    };

    recoverySteps = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = recoverySteps;
      description = "Bounded recovery steps (control-plane/admin-app, probe reconcile, health-job/guest-agent/heartbeat) attempted on missing or stale snapshots.";
    };

    writerStaleSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Maximum age of snapshot generated_at before the writer is stale.";
    };

    probeStaleSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1800;
      description = "Maximum age of snapshot probe timestamps before the probe pipeline is stale.";
    };

    heartbeatStaleSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 900;
      description = "Maximum age of heartbeat timestamps before the heartbeat pipeline is stale.";
    };

    replicationStaleSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 900;
      description = "Maximum age of last_replication_success before replication is stale.";
    };

    alarmCooldownSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1800;
      description = "Cooldown for repeated stale escalation alarms during one ongoing incident.";
    };

    digestHour = lib.mkOption {
      type = lib.types.ints.between 0 23;
      default = 8;
      description = "UTC hour at/after which the daily scoped status digest is sent once per recipient per day.";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      description = "How often the status-digest freshness monitor runs.";
    };

    alertCommand = lib.mkOption {
      type = lib.types.str;
      default = "/run/current-system/sw/bin/secret-alert-mail";
      description = "Notification helper that delivers stale escalations and daily digests from runtime SOPS credentials.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ mailLane secretAlertMail ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 root root -"
    ];

    sops.secrets."mail-status-digest-account-env" = {
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/mail-status-digest-account-env";
      sopsFile = cfg.accountSecretFile;
      key = "mail/account/env";
      restartUnits = [ "mail-status-digest.service" ];
    };

    sops.secrets."mail-status-digest-mailbox-env" = {
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/mail-status-digest-mailbox-env";
      sopsFile = cfg.mailboxSecretFile;
      key = "mailbox/env";
      restartUnits = [ "mail-status-digest.service" ];
    };

    systemd.services.mail-status-digest = {
      description = "Check admin-app status-snapshot freshness, recover stale pipelines and send scoped daily status digests";
      after = [ "network-online.target" "sops-nix.service" "k3s.service" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ cfg.stateDir ];
      path = [
        pkgs.k3s
        pkgs.python3
        pkgs.coreutils
        pkgs.systemd
        pkgs.bash
        pkgs.gitMinimal
      ];
      environment = {
        HOME = "/root";
        MAIL_LANE_STATE_DIR = cfg.stateDir;
        MAIL_LANE_MAILBOX_ENV = "/run/secrets/mail-status-digest-mailbox-env";
        MAIL_LANE_ALERT_CMD = cfg.alertCommand;
        MAIL_LANE_ENVIRONMENT = cfg.environment;
        MAIL_LANE_CONTEXT = cfg.context;
        MAIL_LANE_STATUS_SNAPSHOT_CMD = lib.escapeShellArgs cfg.snapshotCommand;
        MAIL_LANE_STATUS_RECOVERY_FILE = recoveryFile;
        MAIL_LANE_STATUS_RECIPIENTS_FILE = cfg.recipientsFile;
        MAIL_LANE_WRITER_STALE_SECONDS = toString cfg.writerStaleSeconds;
        MAIL_LANE_PROBE_STALE_SECONDS = toString cfg.probeStaleSeconds;
        MAIL_LANE_HEARTBEAT_STALE_SECONDS = toString cfg.heartbeatStaleSeconds;
        MAIL_LANE_REPLICATION_STALE_SECONDS = toString cfg.replicationStaleSeconds;
        MAIL_LANE_STATUS_ALARM_COOLDOWN_SECONDS = toString cfg.alarmCooldownSeconds;
        MAIL_LANE_STATUS_DIGEST_HOUR = toString cfg.digestHour;
        SECRET_ALERT_ACCOUNT_ENV = "/run/secrets/mail-status-digest-account-env";
        SECRET_ALERT_MAILBOX_ENV = "/run/secrets/mail-status-digest-mailbox-env";
        SECRET_ALERT_OPERATOR_MAILBOX_ENV = "/run/secrets/mail-status-digest-mailbox-env";
      };
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        Group = "root";
        WorkingDirectory = cfg.stateDir;
        TimeoutStartSec = "400";
        Nice = 10;
      };
      script = "exec ${mailLane}/bin/mail-lane status-digest";
    };

    systemd.timers.mail-status-digest = {
      description = "Periodic admin-app status-digest freshness monitor and scoped daily digest";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
        Persistent = true;
      };
    };
  };
}
