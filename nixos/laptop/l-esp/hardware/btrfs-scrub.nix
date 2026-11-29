{ pkgs, ... }:

let
  swapfile = "/persist/var/lib/swapfile";
in
{
  # `local.hardware.memory` (profiles/nixos/hardware/memory.nix) owns the zram
  # device now; this file only owns the scrub. The two stay coupled on purpose:
  # the swapfile is live while the root subvolume is scrubbed, and btrfs
  # checksums a continuously-rewritten swapfile into a stream of checksum
  # mismatches, so the swap is taken down for the duration of the scrub.
  services.btrfs.autoScrub.enable = false;

  systemd.services.btrfs-scrub-with-swapoff = {
    description = "Scrub Btrfs after temporarily disabling the swapfile";
    unitConfig.RequiresMountsFor = [
      "/partition-root"
      swapfile
    ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStopSec = "5min";
    };
    path = [
      pkgs.btrfs-progs
      pkgs.gnugrep
      pkgs.util-linux
    ];
    script = ''
      set -euo pipefail

      swap_was_active=0
      if swapon --show=NAME --noheadings | grep -Fxq '${swapfile}'; then
        swap_was_active=1
        swapoff '${swapfile}'
      fi

      restore_swap() {
        if [ "$swap_was_active" = 1 ]; then
          swapon '${swapfile}'
        fi
      }
      trap restore_swap EXIT

      btrfs scrub start -Bd /partition-root
    '';
  };

  systemd.timers.btrfs-scrub-with-swapoff = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "monthly";
      Persistent = true;
      RandomizedDelaySec = "6h";
    };
  };
}
