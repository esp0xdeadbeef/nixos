# Non-default boot specialization that trials the candidate cobalt router.
#
# The default boot entry runs `s-router-cobalt-prod` (see vm-host.nix). This
# specialization runs `s-router-cobalt-new` as host containers in place of the
# production VM, leaving the production image untouched on disk.
#
# Contract (FS-310, FS-770):
# - It is NOT the default boot entry. Selecting `cobalt-router-new` happens at
#   boot time only (GRUB), so a plain reboot returns to production.
# - The carrier watcher is disabled so the candidate and production never race
#   for the shared trunk ports; both instances have activation.startOnBoot off.
# - A reboot-loop guard refuses to reboot twice into the specialization.
# - The deadline is adaptive: brief while egress is broken (windowSeconds),
#   longer while egress works (egressOkWindowSeconds), with state persisted
#   under /persist/cobalt-router-new so post-mortems survive the reboot.
# - Egress is probed from inside the core container; the candidate containers
#   are rendered from prod-network/testing intent+inventory with no vmNics.
{ config, lib, pkgs, inputs, relativeRepo, ... }:

let
  cfg = config.local.cobaltRouterNew;

  stateDir = "/persist/cobalt-router-new";
  logFile = "${stateDir}/host-state.log";
  rebootMarker = "${stateDir}/rebooted-at";
  startedAt = "${stateDir}/started-at";
  # Production generation recorded on every production boot; the trial guard
  # restores it before rebooting so a finished trial cannot boot itself again.
  baseGeneration = "${stateDir}/base-generation";

  prodInstance = "s-router-cobalt-prod";
  newInstance = "s-router-cobalt-new";

  # Only this site's reservations have device secrets; materialising every
  # testing device file would let an unrelated unreadable secret abort the
  # whole sops manifest and take the trial offline.
  cobaltDeviceIds = lib.attrNames (
    import (relativeRepo.sourceModule "prod-network/testing/cobalt-reservations.nix")
  );

  # Egress is probed from inside the `core` container instead of through QGA:
  # there is no VM, and pinging from core exercises the router's own
  # forwarding/NAT that the trial deadline depends on.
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

  # Shared state dump: container, bridge, capture and trial facts.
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
      for b in br-cobalt-lan br-cobalt-wan; do
        echo "## $b"
        ip -br link show master "$b" 2>/dev/null || echo "no members"
        bridge fdb show br "$b" 2>/dev/null | head -40 || true
      done
      echo "--- taps"
      ip -br link 2>/dev/null | grep -E 'tap-(lan-trunk|wan)' || echo none
      echo "--- wan carrier"
      cat /sys/class/net/wan-carrier/carrier 2>/dev/null || echo unknown
    } >>"$log" 2>&1
  '';
in
{
  options.local.sNodusCarrierControls.enable = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Emit the host carrier-control units that start the production router VM
      from the WAN transceiver state. The cobalt-router-new container trial
      disables them because it replaces the VM and must not race it.
    '';
  };

  options.local.cobaltRouterNew = {
    windowSeconds = lib.mkOption {
      type = lib.types.int;
      default = 10 * 60;
      description = ''
        Deadline for the candidate while its egress is BROKEN. Short on
        purpose: the site is down for as long as the candidate is booted, and
        a dead box is not worth watching.
      '';
    };

    egressOkWindowSeconds = lib.mkOption {
      type = lib.types.int;
      default = 2 * 60 * 60;
      description = ''
        Deadline for the candidate while its egress WORKS. Deliberately long so
        the live router can be inspected by hand (routes, conntrack, tcpdump
        while traffic flows). Still finite: a forgotten trial must return the
        site to the production image eventually.
      '';
    };

    probeIntervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = "How often egress is probed and the deadline re-evaluated.";
    };

    verifyIntervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 120;
      description = "How often the candidate's health is recorded during the trial.";
    };

    enableSpecialisation = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Build the `cobalt-router-new` trial specialisation. Disabled by default
        so the trial is opt-in and absent from the production closure; a plain
        reboot never selects it. The rendered container/trial platform binding
        and firewall contracts are owned by the network-* pipeline (FS-310,
        FS-770).
      '';
    };
  };

  # The trial specialisation is only DEFINED when `enableSpecialisation` is
  # true. Omitting the attribute keeps a disabled trial from entering the host
  # closure; a plain reboot never selects it, so production is unaffected.
  config = lib.mkMerge [
    {
      # Production boots clear the loop-guard marker so it cannot survive
      # forever and disarm the deadline for every later trial.
      systemd.services.cobalt-router-new-clear-marker = {
        description = "Clear the cobalt-router-new reboot guard after a production boot";
        wantedBy = [ "multi-user.target" ];
        before = [ "${prodInstance}-vm.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = false;
        };
        script = ''
          set -u
          # Remember the production generation so the trial guard can restore
          # it before rebooting. Create the state directory here because this
          # unit owns that output and must not fail when /persist was rebuilt.
          mkdir -p ${stateDir}
          # Only a production boot may record the base generation; this unit
          # also runs inside the trial.
          cur=$(readlink -f /run/current-system)
          marker=${rebootMarker}
          case "$cur" in
            *cobalt-router-new*)
              # Inside the trial this unit must do NOTHING so it cannot clear
              # the guard marker and end a deliberately open trial.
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
      specialisation.cobalt-router-new.configuration = {
        system.nixos.tags = [ "cobalt-router-new" ];

        # No QEMU envelope for this trial: the candidate is realized as NixOS
        # containers on this host, so no VM may start. Disable the carrier
        # controls in the owning vm-host module so the container trial
        # replaces the VM without racing it while the manager stays intact.
        local.sNodusCarrierControls.enable = false;

        # Rendered containers bind-mount /run/secrets/devices. sops-nix only
        # creates directories it has secrets for, so declare the mount point
        # once sops is up and before any container starts. tmpfiles is too
        # early because sops' /run/secrets tmpfs mounts after it runs.
        systemd.services.s-nodus-secret-dirs = {
          description = "Provide the secret mount points the rendered containers bind";
          after = [ "sops-install-secrets.service" ];
          before = [ "container@.service" ];
          wants = [ "sops-install-secrets.service" ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            mkdir -p /run/secrets/devices
            chmod 0750 /run/secrets/devices
          '';
        };

        # Realize the candidate's containers directly on this host by importing
        # the same rendered model the VM used, without vmNics so the renderer
        # applies host config instead of an image. The deployment host in
        # prod-network/testing/inventory-cobalt.nix supplies this host's real
        # ports (mxl_lan0 trunk, eth1 WAN).
        imports = [
          # Run the capture dumper on this host where the router containers
          # run; the module watches host-side container veths (ve-<name>).
          (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config-routers-without-network/router-capture.nix")

          (import (relativeRepo.module "library/10-vms/nixos-shell-vm/cobalt-router-renderers.nix") {
            inherit inputs lib relativeRepo;
            controlPlaneModelInput = inputs.network-control-plane-model;
            networkRealizationModelInput = inputs.network-realization-model;
            nixosRendererInput = inputs.network-renderer-nixos;
            nebulaRendererInput = inputs.network-renderer-nebula;
            wireguardRendererInput = inputs.network-renderer-wireguard;
            system = "aarch64-linux";
            vmNics = [ ];
            # The realization target is the HOST: these containers run here,
            # so the inventory deployment host and every node's `host` is
            # s-nodus, not the old QEMU envelope name.
            hostName = "s-nodus";
            modelSource = relativeRepo.sourceModule "prod-network/testing";
            selectorFile = "nixos/server/s-nodus/cobalt-router-new.nix";
            # Same model the VM used: cobalt site, testing (latest network-*)
            # inputs. Cobalt-specific filenames, not the neon prod defaults.
            intentFileName = "intent-cobalt.nix";
            inventoryFileName = "inventory-cobalt.nix";
          })
        ];

        # The renderer emits the cobalt Nebula overlay PKI for the core
        # container. This boot entry imports the renderer without the VM host
        # module, so declare the overlay secrets here.
        sops.secrets =
          lib.genAttrs
            [
              "nebula-profile-core-vpn-garnet-cobalt-ca-crt"
              "nebula-profile-core-vpn-garnet-cobalt-crt"
              "nebula-profile-core-vpn-garnet-cobalt-key"
              "garnet-lighthouse-endpoint4"
            ]
            (_: {
              sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-garnet.yaml";
              format = "yaml";
            })
          # Declare the SOPS-materialized device secrets and WAN MAC that the
          # rendered containers bind, matching the VM host module.
          //
          (
            let
              deviceSopsDir = relativeRepo.sourcePath "prod-network/testing/secrets/devices";
            in
            (lib.listToAttrs (
              map
                (id: {
                  name = "cobalt-device-${id}";
                  value = {
                    sopsFile = "${deviceSopsDir}/${id}.sops.yaml";
                    key = "mac";
                    format = "yaml";
                    path = "/run/secrets/devices/${id}";
                  };
                })
                cobaltDeviceIds
            ))
            // (lib.listToAttrs (
              builtins.concatMap
                (name:
                  map
                    (entry: {
                      name = "cobalt-${name}-${entry.path}";
                      value = {
                        sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-vpn-${name}-fields.yaml";
                        key = entry.field;
                        path = "/run/secrets/${name}-${entry.path}";
                      };
                    })
                    [
                      { field = "privateKey"; path = "private-key"; }
                      { field = "endpoint"; path = "endpoint"; }
                      { field = "presharedKey"; path = "preshared-key"; }
                      { field = "publicKey"; path = "public-key"; }
                      # The inventory reads these provider fields as
                      # addressesFile/dnsFile as well as the key fields; all must
                      # be materialized or systemd-nspawn fails the container.
                      { field = "address"; path = "address"; }
                      { field = "dns"; path = "dns"; }
                    ])
                [ "onyx" "opal" ]
            ))
            // {
              # AP config units read cobalt-wifi from /run/secrets.
              "cobalt-wifi" = {
                sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-wifi.yaml";
                key = "";
                path = "/run/secrets/cobalt-wifi";
              };

              "cobalt-wan-mac" = {
                sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-wan-mac.yaml";
                key = "mac";
                format = "yaml";
                path = "/run/secrets/cobalt-wan-mac";
              };

              # The testing inventory's core resolver names
              # /run/secrets/isp-dns. Bind the registered-upstreams secret at
              # the path the model names so dns-provider-forwarders works.
              "cobalt-dns-upstreams" = {
                sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-dns-upstreams.yaml";
                key = "upstreams";
                format = "yaml";
                path = "/run/secrets/cobalt-dns-upstreams";
              };
            }
          );

        # Containers must be able to READ these secrets, not just have sops
        # materialize them on the host:
        #  - core: /run/secrets/cobalt-wan-mac for link init and /run/secrets/
        #    isp-dns for the provider forwarders.
        #  - access-clients / access-iot: per-device identity files under
        #    /run/secrets/devices/<id> joined into the DHCP reservations.
        containers = lib.mkMerge [
          {
            core.bindMounts."/run/secrets/cobalt-wan-mac" = {
              hostPath = config.specialisation.cobalt-router-new.configuration.sops.secrets."cobalt-wan-mac".path;
              isReadOnly = true;
            };
            core.bindMounts."/run/secrets/isp-dns" = {
              hostPath = config.specialisation.cobalt-router-new.configuration.sops.secrets."cobalt-dns-upstreams".path;
              isReadOnly = true;
            };
          }
          (lib.genAttrs [ "access-clients" "access-iot" ] (name: {
            bindMounts = lib.listToAttrs (
              map
                (id: {
                  name = "/run/secrets/devices/${id}";
                  value = {
                    hostPath = config.specialisation.cobalt-router-new.configuration.sops.secrets."cobalt-device-${id}".path;
                    isReadOnly = true;
                  };
                })
                cobaltDeviceIds
            );
          }))
        ];

        local.routerCapture.enable = true;

        # Core WAN veth host-side attachment (FS-770). The renderer owns the
        # host-veth attachment via its platform binding; the renderer emits
        # 40-cor-wan-eca.network with Bridge=br-cobalt-wan. local.sNodusWanAnchor
        # is alert-only and keeps a fail-closed FS-770 warning if that attachment
        # ever regresses; it injects no fallback unit.
        local.sNodusWanAnchor = {
          enable = true;
          bridge = "br-cobalt-wan";
          container = "core";
          interface = "wan";
        };

        # The renderer owns the physical WAN/trunk ports in the container
        # shape (20-eth1, 20-mxl_lan0). Disable the host-side production port
        # rules through the owning option so they cannot shadow rendered units;
        # production keeps them enabled.
        local.sNodusCobaltBridges.managePhysicalPorts = false;

        # The renderer emits 40-vlan30.netdev for the cobalt-clients transit
        # bridge. Keep the host's 20-vlan30.network and let the renderer create
        # the netdev so two netdevs with the same Name do not collide.
        local.sNodusCobaltBridges.ownVlan30Netdev = false;

        # Wi-Fi must follow the host trunk bridge via the owning
        # local.sNodusWifi.trunkBridge option because this container shape has
        # no VM tap. Tenant veth bridge selection is inventory/renderer
        # realization, not host policy (FS-770).
        local.sNodusWifi.trunkBridge = "br-lan-trunk";

        # Host management stays on vlan30; it is the host's own underlay
        # address used by nebula/ssh.

        _module.args.sRouterProdProfile = {
          modelSource = relativeRepo.sourceModule "prod-network/testing";
          labSelector = null;
          productionSelector = "s-nodus";
        };

        # The candidate is realized as host containers; production stays
        # stopped and local.sNodusCarrierControls.enable is disabled in this
        # specialisation so the carrier watcher cannot race it.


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
              echo "candidate:  ${newInstance}"
              echo "production: ${prodInstance} (stopped for this boot)"
              echo "deadline:   ${toString cfg.windowSeconds}s if egress is broken,"
              echo "            ${toString cfg.egressOkWindowSeconds}s if egress works"
              echo "captures:   in the candidate guest, /var/log/net-capture (on its state disk)"
              echo "generation: $(readlink -f /nix/var/nix/profiles/system 2>/dev/null || echo unknown)"
            } >>${logFile} 2>&1
          '';
        };

        # Record candidate health during the trial so a trial that produced no
        # traffic is diagnosable.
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
              printf 'active: %s\n' "$(systemctl is-active ${newInstance}-vm 2>/dev/null || true)"
              printf 'failed: %s\n' "$(systemctl is-failed ${newInstance}-vm 2>/dev/null || true)"
              systemctl show ${newInstance}-vm.service \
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

        # Self-healing trial guard: poll egress and apply the adaptive
        # deadline while persisting the verdict to the trial log.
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
              echo "cobalt-router-new: marker present since $(cat "$marker" 2>/dev/null || echo unknown);" \
                "the host booted back into the specialization, refusing to reboot again" >>${logFile}
              exit 0
            fi

            # Anchor the trial start to THIS boot whenever the recorded value
            # predates boot, so a stale started-at cannot trigger an early
            # reboot loop.
            now_epoch=$(date +%s)
            boot_epoch=$(( now_epoch - $(cut -d. -f1 /proc/uptime) ))
            start=$(cat ${startedAt} 2>/dev/null || true)
            case "$start" in
              "" | *[!0-9]*) start=$boot_epoch ;;
            esac
            if [ "$start" -lt $(( boot_epoch - 120 )) ]; then
              start=$boot_epoch
            fi

            # One recovery attempt per boot, ever, to prevent a guard that
            # restores a generation still booting the candidate from looping.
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

            # Derive the production generation from profile history, falling
            # back to the recorded base-generation file.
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
            # Poll from early boot so a candidate that never boots still
            # returns the site to production when the deadline expires.
            OnBootSec = "60s";
            # OnUnitInactiveSec re-arms a Type=oneshot polling service after
            # the previous run finishes.
            OnUnitInactiveSec = "${toString cfg.probeIntervalSeconds}s";
            Unit = "cobalt-router-new-reboot.service";
            Persistent = false;
          };
        };
      };
    })
  ];
}
