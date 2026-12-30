{ config, lib, pkgs, ... }:
let
  deadline = "2027-01-01";
  prompt = pkgs.writeText "s-agents-hourly-agent-check-prompt.md" (
    builtins.readFile ./hourly-agent-check-prompt.md
  );
  hourlyCheck = pkgs.writeShellApplication {
    name = "s-agents-hourly-agent-check";
    runtimeInputs = [
      pkgs.bash
      pkgs.coreutils
    ];
    text = ''
      set -euo pipefail
      export HOME=/home/deadbeef
      export PATH="/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
      export PI_TELEMETRY=0
      export PI_SKIP_VERSION_CHECK=1
      log=/persist/agent-queue/hourly-agent-check.log
      install -d -m 0755 /persist/agent-queue
      if [ "$(date +%Y%m%d)" -ge 20270101 ]; then
        echo "===== $(date -Is) WARNING: hourly-agent-check is expired (deadline ${deadline}); disable local.hourlyAgentCheck.enable and remove the temporary module =====" >> "$log"
        exit 0
      fi
      if [ -r /home/deadbeef/.config/sops-nix/secrets/deepseek-api ]; then
        DEEPSEEK_API_KEY="$(tr -d '\r\n' < /home/deadbeef/.config/sops-nix/secrets/deepseek-api)"
        export DEEPSEEK_API_KEY
      fi
      if [ -r /home/deadbeef/.config/sops-nix/secrets/xfield-api ]; then
        XFIELD_API_KEY="$(tr -d '\r\n' < /home/deadbeef/.config/sops-nix/secrets/xfield-api)"
        export XFIELD_API_KEY
      fi
      cd /home/deadbeef/github/nixos
      {
        echo "===== $(date -Is) hourly-agent-check ====="
        pi --print --no-session --approve --provider deepseek --model deepseek-flash --thinking low -- "$(cat ${prompt})" || echo "PI_EXIT=$?"
      } >> "$log" 2>&1
    '';
  };
in
{
  options.local.hourlyAgentCheck.enable = lib.mkEnableOption
    "temporary hourly agent-queue/P000 health check on s-agents (remove after ${deadline})";

  config = lib.mkIf config.local.hourlyAgentCheck.enable {
    # This is a temporary operational check with a hard deadline. Keep the
    # warning visible on every s-agents build/eval until the module is removed.
    warnings = [
      "s-agents local.hourlyAgentCheck is a temporary hourly agent check until ${deadline}; disable/remove it after 1 January 2027."
    ];

    environment.systemPackages = [ hourlyCheck ];

    systemd.services.hourly-agent-check = {
      description = "Temporary hourly agent-queue and P000 health check (expires ${deadline})";
      after = [ "network-online.target" "sops-nix.service" ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [
        "/persist"
        "/persist/agent-queue"
        "/home/deadbeef/github"
        "/home/deadbeef/.config/sops-nix/secrets"
      ];
      environment = {
        HOME = "/home/deadbeef";
        PI_TELEMETRY = "0";
        PI_SKIP_VERSION_CHECK = "1";
      };
      serviceConfig = {
        Type = "oneshot";
        User = "deadbeef";
        Group = "users";
        WorkingDirectory = "/home/deadbeef/github/nixos";
        TimeoutStartSec = "1800";
        Nice = 10;
      };
      script = ''
        exec ${hourlyCheck}/bin/s-agents-hourly-agent-check
      '';
    };

    systemd.timers.hourly-agent-check = {
      description = "Hourly temporary agent-queue/P000 health check until ${deadline}";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* *:00:00";
        AccuracySec = "30s";
        Unit = "hourly-agent-check.service";
      };
    };
  };
}
