# Non-default systemd-boot specialization that trials the candidate cobalt
# router on s-nodus.
#
# Production remains the default boot target (./cobalt-router.nix). This
# specialization is a complete non-inherited configuration built from the same
# host modules with the candidate host-container renderer
# (./cobalt-router-new-router.nix) and the testing model/inputs.
{ config, lib, pkgs, relativeRepo, ... }:

let
  cfg = config.local.cobaltRouterNew;

  stateDir = "/persist/cobalt-router-new";
  logFile = "${stateDir}/host-state.log";
  rebootMarker = "${stateDir}/rebooted-at";
  startedAt = "${stateDir}/started-at";
  baseGeneration = "${stateDir}/base-generation";

  nixosContainer = lib.getExe' pkgs.nixos-container "nixos-container";
  corePing = [
    nixosContainer
    "run"
    "core"
    "--"
    "/run/current-system/sw/bin/ping"
    "-c1"
    "-W5"
    "-n"
    "1.1.1.1"
  ];

  dumpState = ''
    set -u
    dir=${stateDir}
    mkdir -p "$dir"
    log=${logFile}

    {
      echo "=== $(date -Is) egress-window=${toString cfg.windowSeconds}s healthy-window=${toString cfg.egressOkWindowSeconds}s"
      echo "--- system"
      uptime
      echo "--- router containers"
      for c in core downstream-selector upstream-selector policy; do
        printf 'container@%s: %s\n' "$c" "$(systemctl is-active "container@$c.service" 2>/dev/null || true)"
      done
      echo "--- router container journal"
      for c in core downstream-selector upstream-selector policy; do
        echo "## $c"
        journalctl -b --no-pager -o short-iso -u "container@$c.service" 2>/dev/null | tail -15 || true
      done
      echo "--- capture volumes"
      du -sh /var/log/net-capture/* 2>/dev/null || echo "no captures"
      ls -la /var/log/net-capture/*/*.pcap* 2>/dev/null | tail -10 || true
      echo "--- bridges"
      for b in br-lan-trunk br-cobalt-wan; do
        echo "## $b"
        ip -br link show master "$b" 2>/dev/null || echo "no members"
        bridge fdb show br "$b" 2>/dev/null | head -40 || true
      done
    } >>"$log" 2>&1
  '';
in
{
  options.local.cobaltRouterNew = {
    windowSeconds = lib.mkOption {
      type = lib.types.int;
      default = 10 * 60;
      description = "Deadline while candidate egress is broken.";
    };

    egressOkWindowSeconds = lib.mkOption {
      type = lib.types.int;
      default = 2 * 60 * 60;
      description = "Deadline while candidate egress works.";
    };

    probeIntervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = "How often egress is probed and the deadline re-evaluated.";
    };

    verifyIntervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 120;
      description = "How often candidate health is recorded during the trial.";
    };

    enableSpecialisation = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Build the non-default cobalt-router-new boot specialisation.";
    };
  };

  config = lib.mkMerge [
    {
      systemd.services.cobalt-router-new-clear-marker = {
        description = "Clear the cobalt-router-new reboot guard after a production boot";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = false;
        };
        script = ''
          set -u
          mkdir -p ${stateDir}
          cur=$(readlink -f /run/current-system)
          marker=${rebootMarker}
          case "$cur" in
            *cobalt-router-new*)
              :
              ;;
            *)
              echo "$cur" >${baseGeneration}
              if [ -e "$marker" ]; then
                echo "clearing cobalt-router-new reboot marker from $(cat "$marker" 2>/dev/null || echo unknown)"
                rm -f "$marker"
              fi
              ;;
          esac
        '';
      };
    }

    (lib.mkIf cfg.enableSpecialisation {
      specialisation.cobalt-router-new = {
        # Complete candidate configuration: do not inherit the default
        # production containers/modules (the candidate renderer owns the same
        # container/network option names).
        inheritParentConfig = false;
        configuration = {
          imports = [
            (import ./host.nix { routerModule = ./cobalt-router-new-router.nix; })
          ];

          system.nixos.tags = [ "cobalt-router-new" ];

          # inheritParentConfig=false does not inherit the flake's build-platform
          # wrapper (native aarch64 vs cross-x86_64); carry the parent's value so
          # the candidate stays buildable in both variants.
          nixpkgs.buildPlatform = config.nixpkgs.buildPlatform;

          systemd.services.cobalt-router-new-banner = {
            description = "Announce the cobalt-router-new trial";
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = false;
            };
            script = ''
              set -u
              mkdir -p ${stateDir}
              date +%s >${startedAt}
              {
                echo "=== trial start $(date -Is)"
                echo "candidate: cobalt-router-new (s-nodus candidate host containers)"
                echo "production default: cobalt-router.nix"
                echo "deadline: ${toString cfg.windowSeconds}s broken / ${toString cfg.egressOkWindowSeconds}s healthy"
                echo "generation: $(readlink -f /nix/var/nix/profiles/system 2>/dev/null || echo unknown)"
              } >>${logFile} 2>&1
            '';
          };

          systemd.services.cobalt-router-new-verify = {
            description = "Record candidate router health during the trial";
            path = [
              pkgs.coreutils
              pkgs.gnugrep
              pkgs.nixos-container
              pkgs.systemd
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = false;
              TimeoutStartSec = "60s";
            };
            script = ''
              set -u
              ${dumpState}
              {
                echo "--- candidate health"
                printf 'core: %s\n' "$(systemctl is-active container@core.service 2>/dev/null || true)"
                systemctl show container@core.service \
                  -p NRestarts -p ActiveEnterTimestamp -p SubState 2>/dev/null || true
                printf 'egress: %s\n' "$(timeout 90 ${lib.escapeShellArgs corePing} >/dev/null 2>&1 && echo ok || echo broken)"
              } >>${logFile} 2>&1
            '';
          };

          systemd.timers.cobalt-router-new-verify = {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnBootSec = "3min";
              OnUnitActiveSec = "${toString cfg.verifyIntervalSeconds}s";
              Unit = "cobalt-router-new-verify.service";
              Persistent = false;
            };
          };

          systemd.services.cobalt-router-new-reboot = {
            description = "End the cobalt-router-new trial and reboot into production";
            path = [
              pkgs.coreutils
              pkgs.gnugrep
              pkgs.nix
              pkgs.nixos-container
              pkgs.systemd
            ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = false;
              TimeoutStartSec = "180s";
            };
            script = ''
              set -u
              marker=${rebootMarker}
              if [ -e "$marker" ]; then
                echo "cobalt-router-new: marker present since $(cat "$marker" 2>/dev/null || echo unknown); refusing to reboot again" >>${logFile}
                exit 0
              fi

              now_epoch=$(date +%s)
              boot_epoch=$(( now_epoch - $(cut -d. -f1 /proc/uptime) ))
              start=$(cat ${startedAt} 2>/dev/null || true)
              case "$start" in
                "" | *[!0-9]*) start=$boot_epoch ;;
              esac
              if [ "$start" -lt $(( boot_epoch - 120 )) ]; then
                start=$boot_epoch
              fi

              boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)
              attempt=${stateDir}/attempted-$boot_id
              if [ -e "$attempt" ]; then
                echo "cobalt-router-new: recovery already attempted on boot $boot_id; not rebooting again" >>${logFile}
                exit 0
              fi
              : > "$attempt"
              now=$(date +%s)
              elapsed=$(( now - start ))

              if timeout 90 ${lib.escapeShellArgs corePing} >/dev/null 2>&1; then
                egress=ok
                deadline=${toString cfg.egressOkWindowSeconds}
              else
                egress=broken
                deadline=${toString cfg.windowSeconds}
              fi

              printf '%s cobalt-router-new egress=%s elapsed=%ss deadline=%ss\n' \
                "$(date -Is)" "$egress" "$elapsed" "$deadline" >>${logFile}

              if [ "$elapsed" -lt "$deadline" ]; then
                exit 0
              fi

              ${dumpState}
              date +%s >"$marker"
              {
                echo "--- trial end"
                echo "egress at end: $egress (deadline ''${deadline}s, elapsed ''${elapsed}s)"
                echo "rebooting to the default boot entry (production)"
                echo "reboot requested at $(date -Is)"
              } >>${logFile} 2>&1

              base=""
              for link in $(ls -1dt /nix/var/nix/profiles/system-*-link 2>/dev/null); do
                target=$(readlink -f "$link" 2>/dev/null || true)
                case "$target" in
                  "" | *cobalt-router-new*) continue ;;
                esac
                base=$target
                break
              done
              if [ -z "$base" ]; then
                base=$(cat ${baseGeneration} 2>/dev/null || true)
              fi
              if [ -n "$base" ] && [ -d "$base" ]; then
                echo "restoring production generation $base before rebooting"
                nix-env -p /nix/var/nix/profiles/system --set "$base" || echo "WARNING: could not restore $base"
              else
                echo "WARNING: no recorded production generation; reboot would stay on the specialization"
              fi

              echo "cobalt-router-new: egress=$egress, ''${elapsed}s elapsed >= ''${deadline}s; rebooting to the default entry"
              systemctl reboot
            '';
          };

          systemd.timers.cobalt-router-new-reboot = {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnBootSec = "60s";
              OnUnitInactiveSec = "${toString cfg.probeIntervalSeconds}s";
              Unit = "cobalt-router-new-reboot.service";
              Persistent = false;
            };
          };
        };
      };
    })
  ];
}
