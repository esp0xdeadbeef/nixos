{ pkgs, ... }:
let
  workspace = "/home/deadbeef/github/autonomous-pentesting-service";
  sessionFile =
    "/home/deadbeef/.pi/agent/sessions/--home-deadbeef-github-autonomous-pentesting-service--/"
    + "2026-12-18T01-53-32-450Z_01a286da-bf22-70a9-a935-0d572ef83889.jsonl";
  tmuxBase = "${pkgs.tmux}/bin/tmux -L agent-chat";
  agentChatStart = pkgs.writeShellScript "agent-chat-start" ''
    set -eu
    if [ -r /home/deadbeef/.config/sops-nix/secrets/deepseek-api ]; then
      export DEEPSEEK_API_KEY="$(tr -d '\r\n' < /home/deadbeef/.config/sops-nix/secrets/deepseek-api)"
    fi
    if [ -r /home/deadbeef/.config/sops-nix/secrets/xfield-api ]; then
      export XFIELD_API_KEY="$(tr -d '\r\n' < /home/deadbeef/.config/sops-nix/secrets/xfield-api)"
    fi
    exec /run/current-system/sw/bin/pi --approve --provider deepseek --model deepseek-flash --session ${sessionFile}
  '';
  chromeProfile = "/home/deadbeef/.config/agent-chrome";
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
      ExecStart = "${pkgs.tmux}/bin/tmux -L agent-chat new-session -d -s chat -c ${workspace} ${agentChatStart}";
      ExecStop = "-${pkgs.tmux}/bin/tmux -L agent-chat kill-session -t chat";
      TimeoutStartSec = "30";
    };
  };

  # Headless Chromium with a localhost-only CDP endpoint for browser tests.
  systemd.services.agent-chrome = {
    description = "Headless Chromium debugging browser for the agent";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig.RequiresMountsFor = [ chromeProfile ];
    serviceConfig = {
      Type = "simple";
      User = "deadbeef";
      Group = "users";
      Environment = env;
      ExecStart = "${pkgs.chromium}/bin/chromium --headless=new --remote-debugging-address=127.0.0.1 --remote-debugging-port=9222 --user-data-dir=${chromeProfile} --no-first-run --no-default-browser-check --disable-dev-shm-usage --disable-gpu about:blank";
      Restart = "always";
      RestartSec = "5s";
      Nice = 10;
    };
  };

  environment.systemPackages = [
    (pkgs.writeShellScriptBin "agent-chat-attach" ''
      exec ${pkgs.tmux}/bin/tmux -L agent-chat attach -t chat
    '')
  ];
}
