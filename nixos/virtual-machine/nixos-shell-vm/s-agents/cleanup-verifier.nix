{ lib, pkgs, ... }:
let
  cleanupVerifier = pkgs.writeShellApplication {
    name = "s-agents-p0-cleanup-verifier";
    runtimeInputs = [
      pkgs.python3
      pkgs.git
      pkgs.coreutils
    ];
    text = ''
      export P0_CLEANUP_VERIFIER_AGENT_QUEUE_SOURCE="${./agent-queue.py}"
      export P0_CLEANUP_VERIFIER_SECRET_ALERT_SOURCE="${./secret-alert-mail.py}"
      exec python3 ${./cleanup-verifier.py} "$@"
    '';
  };
  cleanupVerifierRepair = pkgs.writeShellApplication {
    name = "s-agents-p0-cleanup-verifier-repair";
    runtimeInputs = [
      pkgs.python3
      pkgs.git
      pkgs.coreutils
    ];
    text = ''
      exec python3 ${./cleanup-verifier-repair.py} "$@"
    '';
  };
in
{
  environment.systemPackages = [ cleanupVerifier cleanupVerifierRepair ];

  systemd.services.p0-cleanup-verifier = {
    description = "Verify P0 agent-queue consumed task/trigger cleanup and alert on regressions";
    after = [ "network-online.target" "sops-nix.service" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [
      "/persist"
      "/persist/agent-queue"
      "/persist/home/deadbeef/github"
    ];
    path = [
      pkgs.python3
      pkgs.git
      pkgs.coreutils
    ];
    environment = {
      HOME = "/home/deadbeef";
      AGENT_QUEUE_STATE_DIR = "/persist/agent-queue";
      AGENT_QUEUE_GOALS_DIR = "/persist/agent-queue/goals";
      P0_CLEANUP_VERIFIER_REPO = "/persist/home/deadbeef/github/nixos";
      P0_CLEANUP_VERIFIER_QUEUE_REPO = "/persist/home/deadbeef/github/agent-queue";
      P0_CLEANUP_VERIFIER_AUDIT = "/persist/agent-queue/p0-cleanup-verifier.jsonl";
      P0_CLEANUP_VERIFIER_ALERT_CMD = "/run/current-system/sw/bin/secret-alert-mail";
      P0_CLEANUP_VERIFIER_REMEDIATION_STATE = "/persist/agent-queue/p0-cleanup-verifier-remediation.json";
      P0_CLEANUP_VERIFIER_QUARANTINE_DIR = "/persist/agent-queue/p0-cleanup-quarantine";
      P0_CLEANUP_VERIFIER_LOCK_FILE = "/persist/agent-queue/.lock";
      P0_CLEANUP_VERIFIER_REPAIR_CMD = "/run/current-system/sw/bin/s-agents-p0-cleanup-verifier-repair";
    };
    onFailure = [ "p0-cleanup-verifier-repair.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/agent-queue";
      # Worker selftest + behavior probes can exceed 5 min while the queue is
      # saturated with parallel pi agents; do not kill the verifier before it
      # can write its audit/alert record.
      TimeoutStartSec = "900";
      Nice = 10;
    };
    script = ''
      export PATH="/run/current-system/sw/bin:${lib.makeBinPath [ pkgs.python3 pkgs.git pkgs.coreutils ]}:$PATH"
      exec ${cleanupVerifier}/bin/s-agents-p0-cleanup-verifier
    '';
  };

  # OnFailure hook for p0-cleanup-verifier: queue a P000 repair task for the
  # agent-queue instead of only sending an alert. Independent of the verifier
  # script so a broken verifier can still trigger its own repair.
  systemd.services.p0-cleanup-verifier-repair = {
    description = "Queue a P000 agent-queue task to repair a failed p0-cleanup-verifier";
    unitConfig.RequiresMountsFor = [ "/persist" "/persist/agent-queue" ];
    path = [
      pkgs.python3
      pkgs.git
      pkgs.coreutils
    ];
    environment = {
      HOME = "/home/deadbeef";
      AGENT_QUEUE_STATE_DIR = "/persist/agent-queue";
      AGENT_QUEUE_GOALS_DIR = "/persist/agent-queue/goals";
      P0_CLEANUP_REPAIR_QUEUE = "/persist/home/deadbeef/github/agent-queue/agent-queue/queue.json";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/agent-queue";
      # The helper only reads state.json and writes one trigger file, but it runs
      # as an OnFailure hook while the box is still loaded by the failing
      # verifier (4-minute selftest, load avg >10). A 60s cap was observed to
      # time out and lose the repair trigger; 300s matches the mail-lane units.
      TimeoutStartSec = "300";
      Nice = 10;
    };
    script = ''
      export PATH="/run/current-system/sw/bin:${lib.makeBinPath [ pkgs.python3 pkgs.coreutils ]}:$PATH"
      exec ${cleanupVerifierRepair}/bin/s-agents-p0-cleanup-verifier-repair
    '';
  };

  systemd.timers.p0-cleanup-verifier = {
    description = "Periodic P0 agent-queue cleanup verifier/watchdog";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "6h";
      Persistent = true;
    };
  };
}
