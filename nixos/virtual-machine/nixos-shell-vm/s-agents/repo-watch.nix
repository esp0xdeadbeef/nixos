{ pkgs, ... }:
let
  repoWatch = pkgs.writeShellApplication {
    name = "s-agents-repo-watch";
    runtimeInputs = [
      pkgs.python3
      pkgs.gh
      pkgs.git
      pkgs.coreutils
    ];
    text = ''
      exec python3 ${./repo-watch.py} "$@"
    '';
  };
in
{
  environment.systemPackages = [ repoWatch ];

  systemd.tmpfiles.rules = [
    "d /persist/home/deadbeef/github 0755 deadbeef users -"
  ];

  systemd.services.repo-watch = {
    description = "Clone and fetch all esp0xdeadbeef GitHub repositories for s-agents";
    after = [ "network-online.target" "sops-nix.service" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [
      "/persist/home/deadbeef/github"
      "/persist/agent-queue"
    ];
    path = [
      pkgs.python3
      pkgs.gh
      pkgs.git
      pkgs.coreutils
    ];
    environment = {
      HOME = "/home/deadbeef";
      REPO_WATCHER_OWNER = "esp0xdeadbeef";
      REPO_WATCHER_ROOT = "/persist/home/deadbeef/github";
      REPO_WATCHER_STATE = "/persist/agent-queue/repo-sync-state.json";
      REPO_WATCHER_GH_TOKEN_FILE = "/run/secrets/gh-token";
      REPO_WATCHER_EXTRA_REPOS = "agent-queue business-services private-services www agent-runner";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/home/deadbeef/github";
      TimeoutStartSec = "1800";
      Nice = 10;
    };
    script = ''
      exec ${repoWatch}/bin/s-agents-repo-watch
    '';
  };

  systemd.timers.repo-watch = {
    description = "Periodic esp0xdeadbeef repository fetch/sync";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
  };
}
