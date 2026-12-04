{ pkgs, ... }:
{
  # Watch the network-* GitHub Actions runs on main. The worker is a runtime
  # checkout under /persist/home/deadbeef/router-bot; this unit only provides
  # the boot/timer contract so a rebuild recreates it.
  systemd.services.router-loop = {
    description = "Router GitHub Actions failure queue";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = "/persist/home/deadbeef/router-bot";
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/home/deadbeef/router-bot";
      Environment = [
        "HOME=/home/deadbeef"
        "PATH=/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
        "ROUTER_MODEL=deepseek/deepseek-flash"
        "ROUTER_MAX_ATTEMPTS=2"
        "ROUTER_CI_TIMEOUT=3600"
        "ROUTER_AGENT_TIMEOUT=3600"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "180";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-service.sh";
    };
  };

  systemd.timers.router-loop = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "10min";
      Persistent = true;
    };
  };
}
