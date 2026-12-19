{ pkgs, lib, config, ... }:
let
  # The default agent model comes from the generic agent-model profile, not from
  # a per-unit literal: the host declares its default once and every agent
  # started below inherits it. This is the same choice an interactive
  # workstation defaults to, so the router bot and a human shell do not diverge.
  inherit (config.local.llmClients.agentModel) environment;
  # Change this one value to extend or shorten every router-bot timer. The
  # expiry unit disables the timers at this instant; it never deletes them.
  routerBotEndDate = "2027-01-01 00:00:00";
in
{
  # Job panes (and their tee/pi children) are owned by this long-lived tmux
  # server, not by the router-loop oneshot. That separation lets router-loop use
  # KillMode=control-group without killing a live worker when a scan exits.
  # tmux -D keeps the server in the foreground and turns exit-empty off, so the
  # unit's main process and cgroup remain valid until the server is stopped.
  systemd.services.router-tmux-server = {
    description = "Router bot tmux server for job panes";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = "/persist/home/deadbeef/router-bot";
    serviceConfig = {
      Type = "exec";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/home/deadbeef/router-bot";
      Environment = [
        "HOME=/home/deadbeef"
        "PATH=/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
      ];
      # An upgrade or a server crash can leave a default-socket server behind.
      # It belongs to the old process tree, not to this unit, so clear it before
      # starting the server that owns all future job panes.
      ExecStartPre = "-${pkgs.tmux}/bin/tmux kill-server";
      ExecStart = "${pkgs.tmux}/bin/tmux -D";
      Restart = "on-failure";
      RestartSec = "5s";
      StandardInput = "null";
      KillMode = "control-group";
      TimeoutStopSec = "30";
      Nice = 10;
    };
  };

  # Watch the network-* GitHub Actions runs on main. The worker is a runtime
  # checkout under /persist/home/deadbeef/router-bot; this unit only provides
  # the boot/timer contract so a rebuild recreates it.
  systemd.services.router-loop = {
    description = "Router GitHub Actions failure queue";
    after = [ "network-online.target" "router-tmux-server.service" ];
    wants = [ "network-online.target" "router-tmux-server.service" ];
    unitConfig.RequiresMountsFor = "/persist/home/deadbeef/router-bot";
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/home/deadbeef/router-bot";
      Environment = [
        "HOME=/home/deadbeef"
        "PATH=/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
      ] ++ environment ++ [
        "ROUTER_MAX_ATTEMPTS=1"
        # Measured, not guessed: network-control-plane-model run 47498162281 took
        # 1h59m from created to updated on a cold cache, so the previous 3600s
        # gave up while CI was still running and recorded a green commit as a
        # failed repair. Three hours covers that suite plus queue time.
        "ROUTER_CI_TIMEOUT=10800"
        "ROUTER_AGENT_TIMEOUT=86400"
      ];
      StandardInput = "null";
      # The loop must own only its scan children. Workers live in
      # router-tmux-server.service, so a stopped or timed-out tick can clean its
      # monitor/gh/jq children without terminating a running job.
      KillMode = "control-group";
      TimeoutStopSec = "30";
      # The Actions scan is routinely longer than five minutes: one observed
      # monitor pass took about nine minutes before it even handed the tick to
      # the repository scan. The old 300s limit killed that work and reported a
      # failed unit every time. Leave room for a slow gh response, but keep a
      # finite watchdog.
      TimeoutStartSec = "3600";
      # A restart/stop sends SIGTERM; the loop's cleanup trap exits 143 after
      # killing its scan children, which is an orderly stop, not a failure.
      SuccessExitStatus = "143 130";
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

  # Once a week, audit the bot's own git history and implementation, and let
  # it improve the loop/job/prompt. It may not edit the gate or its own trigger.
  systemd.services.router-self-audit = {
    description = "Weekly router bot self-audit";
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
      ] ++ environment ++ [
        "ROUTER_AGENT_TIMEOUT=86400"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "300";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-self-audit.sh";
    };
  };

  systemd.timers.router-self-audit = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "20min";
      OnCalendar = "*-*-* 04:00:00";
      Persistent = true;
    };
  };

  # Weekly test-integrity audit: only tests changed since the last seen main
  # commit are audited. It may patch tests/fixtures and push main; it may not
  # change implementation code.
  systemd.services.router-test-audit = {
    description = "Weekly router test-integrity audit";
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
      ] ++ environment ++ [
        "ROUTER_AGENT_TIMEOUT=86400"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "300";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-test-audit.sh";
    };
  };

  systemd.timers.router-test-audit = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "30min";
      OnCalendar = "*-*-* 05:00:00";
      Persistent = true;
    };
  };

  # Audit whether the Containerlab/lab tests can actually fail when lab behavior
  # is wrong. This is not a coverage counter; it runs mutation checks and fixes
  # scaffolding tests.
  systemd.services.router-lab-audit = {
    description = "Containerlab/lab usefulness audit";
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
      ] ++ environment ++ [
        "ROUTER_AGENT_TIMEOUT=86400"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "86400";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-lab-audit.sh";
    };
  };

  systemd.timers.router-lab-audit = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2h";
      OnUnitActiveSec = "24h";
      Persistent = true;
    };
  };

  # The performance agent implements the profiler/warmer; this service only
  # dispatches it. The agent may edit router-bot scripts, not systemd units.
  systemd.services.router-perf-audit = {
    description = "Nix evaluation performance agent";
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
      ] ++ environment ++ [
        "ROUTER_AGENT_TIMEOUT=86400"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "300";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-perf-audit.sh";
    };
  };

  systemd.timers.router-perf-audit = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "10min";
      Persistent = true;
    };
  };

  # Runs the profiler the performance agent implements. It is skipped until
  # that script exists, so the first boot does not fail the unit.
  systemd.services.router-nix-profile = {
    description = "Nix evaluation profiler and cache warmer";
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
        "ROUTER_PROFILE_TIMEOUT=14400"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "0";
      Nice = 10;
      IOSchedulingClass = "idle";
      ExecCondition = "${pkgs.bash}/bin/bash -c 'test -x /persist/home/deadbeef/router-bot/bin/router-nix-profile.sh'";
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-nix-profile.sh";
    };
  };

  systemd.timers.router-nix-profile = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2h";
      OnUnitActiveSec = "24h";
      Persistent = true;
    };
  };

  # One end date for every router-bot timer. Extend routerBotEndDate above
  # rather than editing individual units. This disables, never deletes, the
  # timer units and their state.
  systemd.services.router-expire = {
    description = "Disable all router-bot timers at the declared end date";
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-expire.sh";
    };
  };

  systemd.timers.router-expire = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = routerBotEndDate;
      Persistent = true;
    };
  };

  # Periodic scanner for CI cache, lock-file, offline, and deviation signals.
  # The scanner starts one fixer agent; it does not repair CI itself.
  systemd.services.router-ci-audit = {
    description = "CI cache and deviation audit";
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
      ] ++ environment ++ [
        "ROUTER_AGENT_TIMEOUT=86400"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "300";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-ci-audit.sh";
    };
  };

  # Disabled on purpose: a scanner over every network-* failure bypasses the
  # strict upstream-first repo barrier in router-loop.sh. CI signals are now
  # handled by the barrier repo's own loop, not by a second global scanner.
  systemd.timers.router-ci-audit = {
    wantedBy = lib.mkForce [ ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "15min";
      Persistent = false;
    };
  };

  # Run the local neon and cobalt proof chains continuously. A failure starts
  # one fixer agent; the loop does not edit the proof result itself.
  systemd.services.router-proof-chain = {
    description = "Neon and cobalt local proof chain";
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
      ] ++ environment ++ [
        "ROUTER_AGENT_TIMEOUT=86400"
      ];
      StandardInput = "null";
      KillMode = "process";
      # Router evaluations can take 4-8 hours; do not kill a healthy eval at
      # the old ten-minute service timeout.
      TimeoutStartSec = "57600";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-proof-chain.sh";
    };
  };

  systemd.timers.router-proof-chain = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "15min";
      Persistent = true;
    };
  };

  # Always-on NixOS eval watcher. It does not use an LLM to evaluate; it runs
  # the host eval loop and hands every checkout/eval error to one fixer agent.
  systemd.services.router-nixos-eval-watch = {
    description = "NixOS eval watcher and fixer";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = "/persist/home/deadbeef/router-bot";
    serviceConfig = {
      Type = "simple";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/home/deadbeef/router-bot";
      Environment = [
        "HOME=/home/deadbeef"
        "PATH=/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
      ] ++ environment ++ [
        "ROUTER_AGENT_TIMEOUT=86400"
      ];
      StandardInput = "null";
      KillMode = "control-group";
      Restart = "always";
      RestartSec = 30;
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-nixos-eval-watch.sh";
    };
  };
  # The deterministic transaction manager is the only component allowed to
  # merge a pushed FS branch into main. Run it on its own timer as well as from
  # the loop, so a pushed branch cannot sit forever when a loop tick is busy.
  systemd.services.router-txn-manager = {
    description = "Router transaction merge gate";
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
      ] ++ environment ++ [
        "ROUTER_TXN_TEST_TIMEOUT=7200"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "0";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-txn-manager.sh";
    };
  };

  systemd.timers.router-txn-manager = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
      Persistent = true;
    };
  };

  # The other timers watch one component. This one asks whether the whole
  # pipeline is making progress and re-drives the deterministic merge queue
  # when an open transaction is blocked with no live agent.
  systemd.services.router-health-watch = {
    description = "Router global progress watchdog";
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
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "300";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-health-watch.sh";
    };
  };

  systemd.timers.router-health-watch = {
    # The permanent repair supervisor below owns the gate; the one-shot timer
    # would race it and start duplicate agents.
    wantedBy = lib.mkForce [ ];
    timerConfig = {
      OnBootSec = "3min";
      OnUnitActiveSec = "5min";
      Persistent = true;
    };
  };

  # Keep one repair agent in the transaction gate permanently. The timer above
  # is only a watchdog; this service restarts the agent when it exits while the
  # transaction is still open and blocked.
  systemd.services.router-health-repair-supervisor = {
    description = "Permanent router repair-agent supervisor";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "router-tmux-server.service" ];
    wants = [ "network-online.target" "router-tmux-server.service" ];
    unitConfig.RequiresMountsFor = "/persist/home/deadbeef/router-bot";
    serviceConfig = {
      Type = "simple";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/home/deadbeef/router-bot";
      Environment = [
        "HOME=/home/deadbeef"
        "PATH=/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
        "ROUTER_REPAIR_SUPERVISOR_INTERVAL=60"
      ];
      StandardInput = "null";
      KillMode = "control-group";
      Restart = "always";
      RestartSec = 30;
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-health-repair-loop.sh";
    };
  };

  # A dirty worktree is work. Run a dedicated dispatcher; it refuses to start
  # while any Pi agent is alive and never touches protected production paths.
  systemd.services.router-dirty-watch = {
    description = "Router dirty-worktree repair dispatcher";
    after = [ "network-online.target" "router-tmux-server.service" ];
    wants = [ "network-online.target" "router-tmux-server.service" ];
    unitConfig.RequiresMountsFor = "/persist/home/deadbeef/router-bot";
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/home/deadbeef/router-bot";
      Environment = [
        "HOME=/home/deadbeef"
        "PATH=/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "300";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-dirty-dispatch.sh";
    };
  };

  systemd.timers.router-dirty-watch = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
      Persistent = true;
    };
  };

  # Weekly spec refresh and full GAMP validation. The updater updates
  # network-codex-agent/GAMP and ~/github/GAMP-for-agents, rebuilds the
  # content-addressed prelude, and validates every GAMP trace/test/SMS/SMT row.
  systemd.services.router-spec-update = {
    description = "Weekly GAMP spec update and full validation";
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
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "6h";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-spec-update.sh";
    };
  };

  systemd.timers.router-spec-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Sun *-*-* 03:30:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  # Emulated cobalt-new SAT with a Wi-Fi client. Production/current surfaces
  # stay untouched; fake SOPS material and the fake ISP are test-only.
  systemd.services.router-cobalt-new-sat = {
    description = "Run deterministic emulated cobalt-new SAT and report verdict";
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
        "ROUTER_ROOT=/persist/home/deadbeef/router-bot"
        "NIXOS_REPO=/home/deadbeef/github/nixos"
        "SITE_REPO=/home/deadbeef/github/network-site-esp"
        "NETWORK_REPO_DIR=/home/deadbeef/github"
      ];
      StandardInput = "null";
      KillMode = "control-group";
      TimeoutStartSec = "2400";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /home/deadbeef/github/nixos/prod-network/testing/run-cobalt-sat.sh";
    };
  };

  systemd.timers.router-cobalt-new-sat = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 06:30:00";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
  };

  # Test-model KISS review/cleanup. Dispatches a Pi agent when the testing
  # intent/inventory files are not yet marked clean for their current hash.
  systemd.services.router-site-model-review = {
    description = "Dispatch testing site-model KISS cleanup agent";
    after = [ "network-online.target" "router-tmux-server.service" ];
    wants = [ "network-online.target" "router-tmux-server.service" ];
    unitConfig.RequiresMountsFor = "/persist/home/deadbeef/router-bot";
    serviceConfig = {
      Type = "oneshot";
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = "/persist/home/deadbeef/router-bot";
      Environment = [
        "HOME=/home/deadbeef"
        "PATH=/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:/usr/bin:/bin"
      ];
      StandardInput = "null";
      KillMode = "process";
      TimeoutStartSec = "300";
      Nice = 10;
      ExecStart = "${pkgs.bash}/bin/bash /persist/home/deadbeef/router-bot/bin/router-site-model-review-dispatch.sh";
    };
  };

  systemd.timers.router-site-model-review = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 07:00:00";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
  };

}
