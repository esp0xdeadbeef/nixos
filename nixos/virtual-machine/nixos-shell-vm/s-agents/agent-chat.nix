{ pkgs, ... }:
let
  workspace = "/home/deadbeef/github/autonomous-pentesting-service";
  sessionFile =
    "/home/deadbeef/.pi/agent/sessions/--home-deadbeef-github-autonomous-pentesting-service--/"
    + "2026-12-18T01-53-32-450Z_01a286da-bf22-70a9-a935-0d572ef83889.jsonl";
  tmuxBase = "${pkgs.tmux}/bin/tmux -L agent-chat";
  env = [
    "HOME=/home/deadbeef"
    "PATH=/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
    "PI_TELEMETRY=0"
    "PI_SKIP_VERSION_CHECK=1"
  ];
in
{
  # Persistent tmux server for the coding-agent chat. Keep it separate from
  # router-tmux-server so a router-bot restart cannot kill an active chat.
  systemd.services.agent-chat-tmux-server = {
    description = "Persistent tmux server for the pi agent chat";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [ "/home/deadbeef/.pi/agent/sessions" ];
    serviceConfig = {
      Type = "exec";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = workspace;
      Environment = env;
      ExecStartPre = "-${pkgs.tmux}/bin/tmux -L agent-chat kill-server";
      ExecStart = "${tmuxBase} -D";
      Restart = "on-failure";
      RestartSec = "5s";
      StandardInput = "null";
      KillMode = "control-group";
      TimeoutStopSec = "30";
      Nice = 10;
    };
  };

  # Start the migrated chat session once; the tmux server owns the process.
  systemd.services.agent-chat = {
    description = "Persistent pi coding-agent chat session";
    after = [ "network-online.target" "agent-chat-tmux-server.service" ];
    wants = [ "network-online.target" "agent-chat-tmux-server.service" ];
    requires = [ "agent-chat-tmux-server.service" ];
    unitConfig.RequiresMountsFor = [ "/home/deadbeef/github" "/home/deadbeef/.pi" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = workspace;
      Environment = env;
      ExecStartPre = "-${pkgs.tmux}/bin/tmux -L agent-chat kill-session -t chat";
      ExecStart = "${pkgs.tmux}/bin/tmux -L agent-chat new-session -d -s chat -c ${workspace} /run/current-system/sw/bin/pi --approve --session ${sessionFile}";
      ExecStop = "-${pkgs.tmux}/bin/tmux -L agent-chat kill-session -t chat";
      TimeoutStartSec = "30";
    };
  };

  environment.systemPackages = [
    (pkgs.writeShellScriptBin "agent-chat-attach" ''
      exec ${pkgs.tmux}/bin/tmux -L agent-chat attach -t chat
    '')
  ];
}
