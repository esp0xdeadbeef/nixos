{ config, lib, pkgs, ... }:
let
  cfg = config.local.nebulaRollbackGuard;

  guard = pkgs.writeShellApplication {
    name = "s-sigma-nebula-rollback-guard";
    runtimeInputs = [
      pkgs.python3
      pkgs.coreutils
      pkgs.iputils
      pkgs.nix
      pkgs.systemd
    ];
    text = ''
      exec python3 ${../../server/s-sigma-nebula-rollback-guard.py} "$@"
    '';
  };
in
{
  options.local.nebulaRollbackGuard = {
    enable = lib.mkEnableOption "autonomous Nebula lighthouse rollback guard for s-sigma";

    lighthouse = lib.mkOption {
      type = lib.types.str;
      default = "100.64.0.1";
      description = "Nebula lighthouse overlay address probed by the guard.";
    };

    interface = lib.mkOption {
      type = lib.types.str;
      default = "nebula.mesh";
      description = "Nebula tunnel interface the probe ping runs over.";
    };

    pingTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Bounded timeout in seconds for each ping probe.";
    };

    failures = lib.mkOption {
      type = lib.types.ints.positive;
      default = 6;
      description = "Consecutive failed probes required before rollback.";
    };

    minUptime = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600;
      description = "Minimum seconds since boot before a rollback is allowed.";
    };

    target = lib.mkOption {
      type = lib.types.str;
      default = "/nix/store/nmlsyiqpxazcy8zy2xi5pajqvww13c3j-nixos-system-s-sigma-26.11.20261223.a70507a";
      description = "Known-good gen-1446 system closure to switch back to.";
    };

    targetLink = lib.mkOption {
      type = lib.types.str;
      default = "/nix/var/nix/profiles/system-1446-link";
      description = "Fallback generation link resolved when the exact closure is absent.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/nebula-rollback-guard";
      description = "Persistent state and JSONL audit directory under /persist.";
    };

    interval = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = "How often the guard runs.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ guard ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 root root -"
    ];

    systemd.services.s-sigma-nebula-rollback-guard = {
      description = "Autonomous Nebula lighthouse rollback guard for s-sigma";
      after = [ "nebula-mesh.service" "network-online.target" ];
      wants = [ "nebula-mesh.service" "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.RequiresMountsFor = [ cfg.stateDir ];
      path = [
        pkgs.python3
        pkgs.coreutils
        pkgs.iputils
        pkgs.nix
        pkgs.systemd
      ];
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        Group = "root";
        WorkingDirectory = cfg.stateDir;
        TimeoutStartSec = "120";
        Nice = 10;
      };
      script = ''
        exec ${guard}/bin/s-sigma-nebula-rollback-guard \
          --lighthouse ${cfg.lighthouse} \
          --interface ${cfg.interface} \
          --ping-timeout ${toString cfg.pingTimeout} \
          --failures ${toString cfg.failures} \
          --min-uptime ${toString cfg.minUptime} \
          --target ${cfg.target} \
          --target-link ${cfg.targetLink} \
          --state-dir ${cfg.stateDir}
      '';
    };

    systemd.timers.s-sigma-nebula-rollback-guard = {
      description = "Periodic Nebula lighthouse rollback guard timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
        Persistent = true;
      };
    };
  };
}
