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
in
{
  environment.systemPackages = [ cleanupVerifier ];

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
      P0_CLEANUP_VERIFIER_AUDIT = "/persist/agent-queue/p0-cleanup-verifier.jsonl";
      P0_CLEANUP_VERIFIER_ALERT_CMD = "/run/current-system/sw/bin/secret-alert-mail";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/agent-queue";
      TimeoutStartSec = "300";
      Nice = 10;
    };
    script = ''
      export PATH="/run/current-system/sw/bin:${lib.makeBinPath [ pkgs.python3 pkgs.git pkgs.coreutils ]}:$PATH"
      exec ${cleanupVerifier}/bin/s-agents-p0-cleanup-verifier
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
