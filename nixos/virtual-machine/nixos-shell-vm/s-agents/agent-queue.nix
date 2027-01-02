{ lib, pkgs, ... }:
let
  queueStateDir = "/persist/agent-queue";
  agentctl = pkgs.writeShellApplication {
    name = "agentctl";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      set -euo pipefail
      state_dir=/persist/agent-queue
      pause_file=/run/agent-queue/PAUSE
      case "''${1:-status}" in
        pause)
          install -d -m 0755 /run/agent-queue
          touch "$pause_file"
          echo "agent-queue paused"
          ;;
        resume)
          rm -f "$pause_file"
          echo "agent-queue resumed"
          ;;
        kill)
          if [ -r "$state_dir/current.pid" ]; then
            pid="$(tr -d '[:space:]' < "$state_dir/current.pid")"
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
              kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
              echo "sent SIGTERM to active task process group $pid"
            fi
          fi
          install -d -m 0755 /run/agent-queue
          touch "$pause_file"
          echo "agent-queue paused after interrupt"
          ;;
        status)
          if [ -e "$pause_file" ]; then
            echo "state: paused"
          else
            echo "state: running"
          fi
          if [ -r "$state_dir/current.pid" ]; then
            pid="$(tr -d '[:space:]' < "$state_dir/current.pid")"
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
              echo "current_pid: $pid"
            else
              echo "current_pid: none"
            fi
          else
            echo "current_pid: none"
          fi
          if [ -r "$state_dir/state.json" ]; then
            jq '{tasks: (.tasks | map_values(.status))}' "$state_dir/state.json"
          else
            echo "{}"
          fi
          ;;
        *)
          echo "usage: agentctl pause|resume|kill|status" >&2
          exit 2
          ;;
      esac
    '';
  };
  contextLanes = pkgs.writeShellScriptBin "agent-queue-context-lanes" ''
    exec ${pkgs.python3}/bin/python3 ${./../../../../agent-queue/context-lanes.py} "$@"
  '';
in
{
  environment.systemPackages = [ agentctl contextLanes ];

  systemd.tmpfiles.rules = [
    "d /run/agent-queue 0755 deadbeef users -"
    "d ${queueStateDir} 0755 deadbeef users -"
    "d ${queueStateDir}/jobs 0755 deadbeef users -"
    "d ${queueStateDir}/sessions 0755 deadbeef users -"
    "d ${queueStateDir}/goals 0755 deadbeef users -"
  ];

  systemd.services.agent-queue = {
    description = "Long-running P0 pi agent queue worker (internal Git backend)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "sops-nix.service" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [ "/persist" "/home/deadbeef" ];
    path = [
      pkgs.python3
      pkgs.git
      pkgs.coreutils
    ];
    environment = {
      HOME = "/home/deadbeef";
      PYTHONUNBUFFERED = "1";
      PYTHONPYCACHEPREFIX = "/dev/shm";
      PI_TELEMETRY = "0";
      PI_SKIP_VERSION_CHECK = "1";
      AGENT_QUEUE_STATE_DIR = queueStateDir;
      AGENT_QUEUE_PAUSE_FILE = "/run/agent-queue/PAUSE";
      AGENT_QUEUE_REPO = "esp0xdeadbeef/agent-queue";
      AGENT_QUEUE_PATH = "agent-queue/queue.json";
      AGENT_QUEUE_TESTING_QUEUE_PATH = "agent-queue/testing-queue.json";
      AGENT_QUEUE_GITHUB_QUEUE_GIT = "1";
      AGENT_QUEUE_BRANCH = "main";
      AGENT_QUEUE_POLL_SECONDS = "30";
      AGENT_QUEUE_MODEL = "deepseek-flash";
      # Adaptive queue-grabber reasoning: every agent starts at off/none and
      # retries at that level before escalating; max is the last resort and can
      # re-segment over low/off subagents. deepseek-v4-pro is never used here.
      AGENT_QUEUE_THINKING_LADDER = "off,off,off,low,low,high,max";
      AGENT_QUEUE_TASK_WORKERS = "4";
      AGENT_QUEUE_SEGMENT_WORKERS = "24";
      AGENT_QUEUE_MAX_SEGMENTS = "12";
      AGENT_QUEUE_ONE_SHOT_TIMEOUT_SECONDS = "1800";
      # 24 h goal loop cap + 10 min grace; tasks may override with timeout_seconds.
      # Segments inherit this task timeout unless AGENT_QUEUE_SEGMENT_TIMEOUT_SECONDS
      # is explicitly set to a lower cap.
      AGENT_QUEUE_TIMEOUT_SECONDS = "87000";
      AGENT_QUEUE_ENDPOINT_TIMEOUT_SECONDS = "10";
      AGENT_QUEUE_GIT_URL_FILE = "/run/secrets/agent-git-endpoint";
      AGENT_QUEUE_GIT_PSK_FILE = "/run/secrets/agent-git-psk";
      AGENT_QUEUE_GIT_PREVIOUS_PSK_FILE = "/run/secrets/agent-git-previous-psk";
      AGENT_QUEUE_DEEPSEEK_KEY_FILE = "/home/deadbeef/.config/sops-nix/secrets/deepseek-api";
      PI_SECRET_AUDIT_FILE = "/persist/agent-queue/secret-audit.jsonl";
      PI_SECRET_ALERT_CMD = "secret-alert-mail";
    };
    serviceConfig = {
      Type = "simple";
      User = "deadbeef";
      Group = "users";
      RuntimeDirectory = "agent-queue";
      RuntimeDirectoryMode = "0755";
      RuntimeDirectoryPreserve = true;
      WorkingDirectory = queueStateDir;
      Restart = "always";
      RestartSec = "10";
      TimeoutStopSec = "30";
      KillMode = "control-group";
      Nice = 10;
    };
    script = ''
      export PATH="/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:${lib.makeBinPath [ pkgs.python3 pkgs.git pkgs.coreutils ]}:/usr/bin:/bin"
      # PAUSE lives in /run/agent-queue (cleared on reboot); drop any legacy
      # persistent marker so only the runtime operator pause remains.
      rm -f ${queueStateDir}/PAUSE
      exec ${pkgs.python3}/bin/python3 ${./agent-queue.py}
    '';
  };
}
