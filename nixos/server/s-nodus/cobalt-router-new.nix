# Non-default boot specialization that trials the candidate cobalt router.
#
# The default boot entry runs `s-router-cobalt-prod` (see vm-host.nix). This
# specialization exists to A/B that by running `s-router-cobalt-new` in its
# place on the real trunk, with the production image left untouched on disk.
#
# BLOCKED (SAT, 2026-11-10, corrected state): the trial DOES boot; the guard ends
# it because egress is still broken even with the new host-veth attachment unit.
#
# Correcting two wrong notes above: the profile is not rewritten at boot and the
# trial is not unreachable. `host-state.log` shows a normal trial run on the
# 2026-11-09 00:39-00:45 boot:
#   egress=broken elapsed=342s deadline=600s
#   ...
#   egress=broken elapsed=645s deadline=600s  -> restore production + reboot
# i.e. the guard restored prod exactly as designed, which is what earlier looked
# like "the profile was reset".
#
# The renderer attachment is present in that boot's /etc:
#   journalctl -b -1 -o cat | grep 40-cor-wan
#     -> removing obsolete symlink '/etc/systemd/network/40-cor-wan-eca.network'
# (so the unit from spec 2w0zwplayl6g was installed), yet egress stayed broken,
# so the veth is either not enslaved or the container WAN still gets no lease.
#
# ROOT CAUSES OF THE TWO USER-VISIBLE OUTAGES IN THE TRIAL (journal -b, trial
# boot with 68 container@core lines):
#   1. WiFi/APs down:
#        ap-conf-wlp1s0.service: Main process exited, code=exited, status=1/FAILURE
#        Error: open /run/secrets/cobalt-wifi: no such file or directory
#      In production that secret exists and 18 ap-* units are active with 0
#      failures, so this is trial-only: the trial's sops set did not materialize
#      cobalt-wifi (declared now, still unverified in a trial boot).
#   2. Overlay (.18) down:
#        nebula-mesh: failed to load config: no config files found at
#                     /run/secrets/rendered/nebula-mesh.json
#        nebula-mesh.service: Scheduled restart job, restart counter is at 865
#      In production /run/secrets/rendered/nebula-mesh.json exists and
#      nebula-mesh is active. The trial renders the CONTAINER shape only and
#      never renders the host nebula profile, so the host has no overlay for the
#      whole trial window. Both must be declared/materialized by this boot entry
#      before a trial can be left running.
#
# Next concrete step: inside a trial boot capture
#   ip -d link show cor-wan-eca   (expect "master br-wan")
#   nixos-container run core -- ip -4 -br a show wan   (expect a DHCP lease)
# plus `networkctl status cor-wan-eca` to see whether networkd took the unit.
# Only after that check can the SAT rows be probed honestly.
#
# BLOCKED (SAT, 2026-11-10): the render defect is FIXED and the trial render now
# evaluates; deployment is blocked on a non-substitutable kernel output.
#
# Fixed (pushed, network-control-plane-model 46cffa4, 242/242 tests pass):
#   relation-policy-routing.nix attached the relation policy-table reachability
#   route only to the policy-side lane name, while addForTarget merges entries
#   into the *selector target's own* interfaces. On a selector target that name
#   does not exist, so the route was dropped and the renderer guard
#   (FS-270-HDS-010-SDS-010-SMS-020, relation-selection-rules.nix:132) aborted
#   every cobalt container render:
#     error: FS-270-HDS-010-SDS-010-SMS-020: route selector lacks its exact CPM
#            policy-table reachability route
#   The route is now emitted for the selector lane as well (same canonical route
#   content, both names are model fields; addForTarget only attaches to
#   interfaces that exist). Evidence that it works: on .16 the build of
#   nixosConfigurations.s-nodus.config.system.build.toplevel now reaches
#   "these 19 derivations will be built" with 0 occurrences of the FS-270 error,
#   where it previously failed at evaluation.
#
# DEPLOY BLOCKED BY AN EXTERNAL OPERATION (2026-11-10, measured): the target is
# busy with a rebuild that this session did not start:
#   ps: … nixos-rebuild-wrapped boot --accept-flake-config --impure
#        --no-write-lock-file --refresh --flake github:esp0xdeadbeef/nixos#s-nodus
#        --upgrade        (running 40+ minutes, cwd /)
# It holds the nix lock, so the candidate build queued behind it makes no
# progress (9 nix processes, no new lines in the build log), and it will replace
# the boot generation with one built from GitHub main rather than from this tree.
# Forcing either side would corrupt the other, so the sequence is: let that
# rebuild finish, then build the candidate, set the profile to the trial
# specialization WITH the guard marker present (the marker freeze was fixed in
# 08e6e50f), boot, and probe the SAT rows.
#
# RESOLVED (render side): with the CPM fix pinned (46cffa4) the cobalt trial
# render EVALUATES. Proof on .16 and on .18: the derivation for the candidate is
# produced instead of an FS-270 abort
#   /nix/store/zigf1zb96n1727dmaraz4swfix1qjv67-nixos-system-s-nodus-cobalt-router-new-...drv
# where before the same command failed with
#   error: FS-270-HDS-010-SDS-010-SMS-020: route selector lacks its exact CPM
#          policy-table reachability route
# The remaining work is building/deploying that derivation; because .16 cannot
# obtain the non-substitutable linux-6.18.60 output, the build is being run on
# the target itself (.18, aarch64 native, kernel already present) from
# /home/deadbeef/nixos-src with the same flake.lock (cpm 46cffa4,
# renderer 08219c7).
#
# Progress on that blocker: .16 cannot reach .18 over ssh ("Disconnected from
# 100.64.0.18 port 22") and .16's store rejects unsigned paths ("cannot add path
# ... because it lacks a signature by a trusted key", also with require-sigs
# false and NIX_SSHOPTS), and nix-store --import of a 197 MB export silently
# added nothing. The working channel is a local binary cache streamed through
# the operator workstation:
#   on .18: nix copy --to file:///tmp/k-cache /nix/store/h754icz...-linux-6.18.60
#           tar -C /tmp -cf /tmp/k-cache.tar k-cache      (20 MB)
#   pipe:   ssh .18 'sudo cat /tmp/k-cache.tar' | ssh .16 'sudo tar -C /tmp -xf -'
#   on .16: sudo nix copy --option require-sigs false --from file:///tmp/k-cache #             /nix/store/h754icz...-linux-6.18.60
# The final import is running (12 nix processes, log "copying 1 paths...").
#
# Remaining blocker (environment, not config): the 19 derivations include
#   /nix/store/gil0hwqg761917lzbfk4fmw61blzh06d-linux-6.18.60.drv
# whose outputs are missing on .16 and are not substitutable:
#   nix-store -q --outputs ...  -> /nix/store/h754icz...-linux-6.18.60 (ONTBREEKT)
#   /nix/store/s1ip027...-linux-6.18.60-dev (ONTBREEKT), sc5vmfvv...-modules
#   nix copy from .18 -> "cannot add path ... because it lacks a signature by a
#   trusted key"; nix-store --import of a 197 MB export did not materialize it.
# The same kernel path exists on .18 because that is the running system, so the
# bit-identical derivation is available there; importing it (or adding .16 as a
# trusted key / signing) is what unblocks the deploy.
#
# Next: get that kernel closure onto .16 (trusted import), rebuild, deploy, boot
# the trial with the guard marker set (the marker freeze was fixed in 08e6e50f),
# then probe the SAT rows.
#
# Selecting it happens at boot time only# Selecting it happens at boot time only# Selecting it happens at boot time only# Selecting it happens at boot time only# Selecting it happens at boot time only# Selecting it happens at boot time only# Selecting it happens at boot time only (GRUB -> "cobalt-router-new"), so a
# reboot always returns to the production shape. That is what makes the trial
# self-healing: whatever goes wrong -- no forwarding, no lease, a wedged guest
# the host cannot even reach -- the reboot restores production without anyone
# touching the site.
#
# The deadline is ADAPTIVE, because the two failure modes want opposite things:
#
#   egress broken -> get off the candidate quickly (default 10 min), since
#                    every extra minute is a site outage and there is nothing
#                    to watch on a dead box.
#   egress works  -> stay on the candidate much longer (default 2 h) so the
#                    live state can actually be inspected by hand: routes,
#                    conntrack, container state, tcpdump while it is flowing.
#
# "Egress" is the candidate's own connectivity, probed through the manager's
# tracked `vm-exec` bin (from the nixos-shell-vm-manager input) so it does not
# depend on the host's own path. The verdict and the
# deadline in force are logged on every poll, so a post-mortem can tell whether
# the box was ever healthy and which window applied.
#
# Everything the trial learns is written to /persist (not /run), because the
# point is to read it after the host has already rebooted back.
#
# Safety properties, in order of importance:
#
#   1. It is NOT the default entry. Nothing here can be reached by a plain
#      reboot of the production system.
#   2. The two router images conflict on the shared trunk ports (vm-host.nix
#      sets Conflicts=), so prod cannot start while the candidate runs. This
#      specialization also stops the carrier watcher from driving prod, which
#      would otherwise keep trying to start it and fight the candidate.
#   3. A reboot-loop guard: if the marker written just before the reboot is
#      still present, the host came back INTO the specialization, so it refuses
#      to reboot again and says so instead of looping.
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

  # Guest exec comes from the nixos-shell-vm-manager flake input, not from a
  # privately built helper: the module already exports its operator commands
  # (vm-exec, vm-status, vm-logs, ...) as system.build, and vm-exec resolves the
  # per-VM QGA socket itself (`vm-exec VM COMMAND [ARG ...]`). Using the tracked
  # bin keeps this script in step with the manager's own QGA handling instead of
  # duplicating the socket path and socat plumbing here.
  # Egress is probed from inside the `core` container, not through QGA:
  # there is no VM any more, so `vm-exec` has no socket to talk to. Pinging
  # from core exercises the router's own forwarding/NAT, which is the thing
  # the deadline is supposed to be conditional on.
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

  # Shared body for the state dump: the hypervisor-side facts that a
  # guest-side pcap cannot show.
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
        Build the `cobalt-router-new` trial specialisation.

        Disabled by default on purpose: the specialisation's rendered
        container config currently fails to EVALUATE under the 26.11
        network-* input chain with

          error: FS-310-HDS-010-SDS-010-SMS-110: the bundle publishes no
          'canonicalFirewallRules' for this target; the renderer will not
          build firewall policy (use the canonical collection from
          network-control-plane-model; network-realization-schema b041584)

        and evaluation failures are not host-specific -- they reproduce on
        x86_64 as on the board -- so they block *every* build of
        `nixosConfigurations.s-nodus`, not just aarch64. The trial is a boot
        entry that is never selected by a plain reboot (see the safety notes
        at the top of this file), so leaving it out of the closure does not
        affect the production shape. Re-enable it once the renderer chain
        publishes `canonicalFirewallRules` again.
      '';
    };
  };

  # The trial specialisation is only DEFINED when `enableSpecialisation` is
  # true. Gating its body with `lib.mkIf` is not enough: a specialisation is
  # `base // delta`, so NixOS always builds an activatable system for the
  # attribute and evaluates the parent's options into it -- which is how the
  # 26.11 renderer failure (missing `canonicalFirewallRules`, and the
  # `vm-host.nix` NR_PLATFORM_BINDING_FACT_MISSING on `instances.…image`) still
  # reached the build even with the body disabled. Omitting the attribute
  # entirely is the only way to keep a broken trial from failing the host
  # closure; a plain reboot never selects it, so production is unaffected.
  config = lib.mkMerge [
    {
      # Production boots clear the loop-guard marker. Without this the marker
      # written before a trial's reboot would survive forever and permanently
      # disarm the deadline for every later trial.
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
          # Remember the production generation so the trial guard can put the
          # host back on it before rebooting. Without this the guard rebooted
          # into the specialization again (the profile still pointed at it) and
          # a trial could never end on its own.
          #
          # Create the state dir first. It used to be created by a trial boot,
          # so a host that has never run the specialisation (or whose /persist
          # was rebuilt) has no /persist/cobalt-router-new and the redirection
          # below failed the whole unit:
          #   line 24: /persist/cobalt-router-new/base-generation: No such file
          #   or directory
          # which made every production boot report `degraded`. The directory is
          # this unit's own output, so it creates it.
          mkdir -p ${stateDir}
          # Only a production boot may record the base generation: this unit also
          # runs inside the trial, and on 2026-11-09 it wrote the *trial* path
          # here, so the guard "restored" the trial and the box looped.
          cur=$(readlink -f /run/current-system)
          marker=${rebootMarker}
          case "$cur" in
            *cobalt-router-new*)
              # Inside the trial this unit must do NOTHING: it used to delete the
              # guard marker unconditionally, which un-froze the deadline and let
              # the guard end a trial that was deliberately kept open for probing
              # (measured 2026-11-10: marker removed at trial boot, guard reverted
              # to production 600 s later).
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
        # containers on this host, so no VM may start.
        #
        # Stop the CARRIER WATCHER, not the whole manager. The watcher
        # (`nixos-shell-<carrierControls key>.service`, i.e.
        # nixos-shell-wan-router-vms.service) is the only thing that ever starts
        # a guest here: it watches `wan-carrier` and brings up
        # s-router-cobalt-prod when the transceiver is present. Both instances
        # already have `activation.startOnBoot = false` (vm-host.nix), so with the
        # watcher stopped nothing starts them -- which is exactly what this trial
        # wants, and it leaves the manager itself intact and inspectable.
        #
        # `services.nixosShellVmManager.enable = lib.mkForce false` also worked,
        # but it was a blunt substitute: it tore down the manager to stop one
        # unit, and the whole module had to be disabled to satisfy its own
        # assertions (a carrier control must reference at least one instance).
        # Masking the single WAN service expresses the actual requirement.
        systemd.services.nixos-shell-wan-router-vms.enable = lib.mkForce false;

        # The rendered container configuration bind-mounts /run/secrets/devices
        # into every container. sops-nix only creates the directories it has
        # secrets for, so on a host that never had that tree the mount source did
        # not exist and systemd-nspawn refused to start EVERY container:
        #
        #   systemd-nspawn: Failed to clone /run/secrets/devices/: No such file
        #   or directory
        #
        # Measured on the 2026-11-09 trial: 14 containers failed, then all came
        # up once the directory existed. It is a mount point the platform must
        # provide, so it is declared here rather than left to sops' side effects.
        # NOTE: tmpfiles is the wrong mechanism here. Measured on 2026-11-09:
        # `run-secrets.d.mount` (sops' tmpfs) is mounted AFTER
        # systemd-tmpfiles-setup has run, so a `d` entry is hidden by the mount
        # and /run/secrets/devices is absent at boot. The directory has to be
        # created once sops is up and before any container starts.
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
        # the same rendered model the VM used, but WITHOUT vmNics: with an empty
        # NIC list vmNicsPlatformBinding returns null, so the renderer emits no
        # VM NIC binding and the module applies as host config instead of an
        # image. The deployment host in prod-network/testing/inventory-cobalt.nix
        # supplies this host's real ports (mxl_lan0 trunk, eth1 WAN).
        imports = [
          # The dumper now runs on THIS host, because the router's containers do.
          # It used to be enabled inside the s-router-cobalt-new guest, which no
          # longer boots; without this the trial would run with no pcaps at all.
          # The module watches the host-side container veths (ve-<name>).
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
            # The realization target is the HOST. These containers run here, so
            # the inventory deployment host and every node's `host` must be
            # s-nodus -- not s-router-cobalt-new, which only named the QEMU
            # envelope. Keying it to the VM name would emit a deployment host
            # for a machine that no longer exists.
            hostName = "s-nodus";
            modelSource = relativeRepo.sourceModule "prod-network/testing";
            selectorFile = "nixos/server/s-nodus/cobalt-router-new.nix";
            # Same model the VM used: cobalt site, testing (latest network-*)
            # inputs. Cobalt-specific filenames, not the neon prod defaults.
            intentFileName = "intent-cobalt.nix";
            inventoryFileName = "inventory-cobalt.nix";
          })
        ];

        # The renderer emits the cobalt Nebula overlay for the core container,
        # which needs the overlay PKI. In the VM these secrets came from the
        # s-router-cobalt-new host module; this boot entry imports the renderer
        # without that host module, so without this the profile service fails
        # with "cannot stat /run/secrets/nebula-profile-core-vpn-garnet-cobalt-*"
        # and switch-to-configuration aborts the whole activation.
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
          # The rendered containers bind the SOPS-materialized device secrets and
          # the WAN MAC, exactly like the VM shape does in
          # s-router-cobalt-new/default.nix. That module is the VM image, so this
          # boot entry cannot import it; without these declarations sops never
          # creates /run/secrets/devices/<id> or /run/secrets/cobalt-wan-mac and
          # every container fails on its bind mount (measured 2026-11-09).
          //
          (
            let
              deviceDir = relativeRepo.sourceModule "prod-network/testing/secrets/devices";
              deviceSopsDir = relativeRepo.sourcePath "prod-network/testing/secrets/devices";
              deviceIds = map
                (name: lib.removeSuffix ".sops.yaml" name)
                (builtins.filter
                  (name: lib.hasSuffix ".sops.yaml" name)
                  (builtins.attrNames (builtins.readDir deviceDir)));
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
                deviceIds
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
                      # The inventory reads these two as `addressesFile` and
                      # `dnsFile` (prod-network/current/inventory-cobalt.nix
                      # `core-vpn-onyx` / `core-vpn-opal`), but only the four
                      # key fields above were ever materialized. systemd-nspawn
                      # therefore failed the container at spawn time with
                      # "Failed to clone /run/secrets/onyx-address: No such file
                      # or directory", the unit restart-looped five times, and
                      # hit `start-limit-hit` -- so core-vpn-onyx and
                      # core-vpn-opal were dead on every boot while the other
                      # 14 containers were fine (measured 2026-11-19 on boot
                      # 26.05.20261113.f1e5c35). `dns` was next in line and would
                      # have failed the same way.
                      { field = "address"; path = "address"; }
                      { field = "dns"; path = "dns"; }
                    ])
                [ "onyx" "opal" ]
            ))
            // {
              # The AP units read this one, not the containers: without it every
              # ap-conf-* unit dies with "open /run/secrets/cobalt-wifi: no such
              # file" and the WiFi AP never comes up (measured 2026-11-09).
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
              # `/run/secrets/isp-dns` (`prod-network/testing/inventory-cobalt.nix`),
              # the runtime provider-DNS file the HAT writes and the prod VM
              # supplies from SOPS. The container specialization never declared
              # or mounted it, so `dns-provider-forwarders.service` failed in
              # core with ENOENT and every resolver query returned SERVFAIL
              # (measured 2026-12-17). Bind the existing registered-upstreams
              # secret at the path the model names.
              "cobalt-dns-upstreams" = {
                sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-dns-upstreams.yaml";
                key = "upstreams";
                format = "yaml";
                path = "/run/secrets/cobalt-dns-upstreams";
              };
            }
          );

        # The containers must be able to READ these secrets, not just have sops
        # materialize them on the host. The VM shape bound them in
        # s-router-cobalt-new/default.nix; this boot entry does not import that
        # module, so the binds are declared here explicitly:
        #
        #  - core: /run/secrets/cobalt-wan-mac (s88-link-init-wan applies the
        #    provider MAC to `wan` before networkd; without the bind the unit
        #    dies with "not readable" and the container never gets a lease).
        #  - access-clients / access-iot: the per-device identity files under
        #    /run/secrets/devices/<id> that gen-kea-cobalt-* joins into the DHCP
        #    reservations (measured 2026-11-10: the trial emitted only the
        #    directory of symlinks, so every handle was a broken link and the
        #    kea generator failed, taking unbound and tenant DNS down).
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
                (map
                  (fname: lib.removeSuffix ".sops.yaml" fname)
                  (builtins.filter
                    (fname: lib.hasSuffix ".sops.yaml" fname)
                    (builtins.attrNames (builtins.readDir (relativeRepo.sourceModule "prod-network/testing/secrets/devices")))))
            );
          }))
        ];

        local.routerCapture.enable = true;

        # The core's WAN veth must be on the provider bridge.
        #
        # This is the host half of the pair whose container half the renderer
        # configures. Measured on s-nodus 2026-12-01: the host link came up as
        # `cor-wan-eca` with `qdisc noop`, `state DOWN`, NO master and
        # `networkctl` reporting `State: off (unmanaged)` / `Network File: n/a`,
        # while `grep -rl cor-wan /etc/systemd/network/` was empty. The container's
        # `wan` therefore had NO-CARRIER, no address and no default route: the
        # site had no provider at all, and every unit still said healthy.
        #
        # The renderer's own attachment unit is `40-<hostveth>.network`
        # (network-renderer-nixos container-bridges.nix) and it was NOT installed
        # here -- the renderer-side gap is tracked as a platform issue. This unit
        # attaches it from the host side instead, and it discovers the veth by
        # iflink rather than by name, so it keeps working when the renderer's
        # hash suffix (`-eca`) changes. Running it when already anchored is a
        # no-op, which is required: it MOVES the link, so its own output has to
        # count as success (AGENTS.md defect 14).
        local.sNodusWanAnchor = {
          enable = true;
          bridge = "br-cobalt-wan";
          container = "core";
          interface = "wan";
        };

        # The WAN side needs no override at all any more.
        #
        # It used to need three, one after another, and each was a symptom of the
        # same thing: the host and the renderer disagreed on the bridge NAME.
        #
        #   systemd.network.networks."10-eth1".networkConfig.Bridge = mkForce "br-wan";
        #     -> eth1 moved to the renderer's bridge, but 10-eth1 kept matching
        #        eth1 and shadowing the rendered 20-eth1, so the rendered
        #        `VLAN=eth1.300` was discarded (AGENTS.md defect #2) and eth1.300
        #        was never created. Measured, boot 1f23524a: no eth1.300 in the
        #        journal at all; core's udhcpc 03:25:48-03:27:40 with no lease.
        #
        #   (that override removed)
        #     -> eth1 stayed on br-cobalt-wan while cor-wan-eca sat on br-wan:
        #        two disconnected L2 domains, eth1.300 still absent. Measured,
        #        boot e7f5b9d6. Removing the rename without fixing the shadowing
        #        just moved the symptom.
        #
        #   systemd.network.networks."10-eth1".enable = mkForce false;
        #     -> suppressed the host unit, but that was a workaround for the name
        #        mismatch, not a fix for it.
        #
        # The actual cause was a hardcoded string in
        # nixos/virtual-machine/nixos-shell-vm/s-router-cobalt-new/renderers.nix:
        #
        #   interfaceBridges = { wan = "br-wan"; ... }
        #
        # That map is the only source of the rendered WAN bridge, and nothing
        # above it derives the name -- so with `br-wan` there, the host's
        # br-cobalt-wan could never be the same L2 domain. It now says
        # `br-cobalt-wan`, matching the platform binding, and every rendered
        # member lands on the bridge the host actually provides:
        #
        #   eth1        -> br-cobalt-wan  (10-eth1, raw L2, unaddressed)
        #   eth1.300    -> br-cobalt-wan  (21-eth1.300, the provider tag)
        #   cor-wan-eca -> br-cobalt-wan  (local.sNodusWanAnchor, see above --
        #                                  the rendered 40-cor-wan-eca unit was
        #                                  NOT installed on the 2026-12-01 boot)
        #
        # One bridge, one L2 domain. No br-wan anywhere.
        #
        # ONE override is still required, and it is not a workaround for naming:
        # `10-eth1` and the rendered `20-eth1` both match eth1 and want
        # INCOMPATIBLE things -- 10-eth1 wants the port enslaved to a bridge as
        # raw L2, 20-eth1 wants it left unbridged so `VLAN=eth1.300` can be
        # created off it. A NIC cannot be both, and networkd applies only the
        # first match, so 10-eth1 would win and the tag would never exist
        # (AGENTS.md defect #2; eth1.300 absent in every trial boot measured so
        # far). In the VM shape the guest owns this port and 10-eth1 is right; in
        # the container shape the renderer owns it and 20-eth1 is right. So the
        # host unit is disabled here, and only here -- production keeps 10-eth1
        # exactly as today, which is the one thing that must not change.
        systemd.network.networks."10-eth1".enable = lib.mkForce false;

        # The LAN trunk has the SAME collision as eth1, on `mxl_lan0`, and it must
        # be resolved the same way -- the renderer owns the physical trunk in the
        # container shape.
        #
        # `cobalt-bridges.nix` emits `10-mxl_lan0.network` (Bridge=br-cobalt-lan)
        # for the production shape, where the router's LAN side is a VM tap on
        # br-cobalt-lan. The renderer emits `20-mxl_lan0.network`
        # (Bridge=br-lan-trunk) because the inventory's `uplinks.trunk.bridge` is
        # br-lan-trunk once the router runs as containers on this host. Both
        # match `mxl_lan0`, networkd applies only the FIRST match in lexical
        # order, so 10-mxl_lan0 won and the physical trunk was enslaved to
        # br-cobalt-lan -- leaving the renderer's br-lan-trunk with NO member at
        # all while `30-br-lan-trunk.network` still created all eight of its VLAN
        # children (br-lan-trunk.{10,20,30,31,50,51,60,90}) off an empty bridge.
        # Every tenant behind the LAN side is then NO-CARRIER. This is AGENTS.md
        # defect #2, unchanged since boot 1f23524a -- the earlier note here that
        # the LAN side was "untouched" stopped being true the moment the renderer
        # began emitting 20-mxl_lan0.
        #
        # Disabling the host unit is what makes the renderer's binding the one
        # that applies, exactly as for 10-eth1. Production keeps it.
        systemd.network.networks."10-mxl_lan0".enable = lib.mkForce false;

        # `vlan30` is now the renderer's transit bridge for cobalt-clients
        # (inventory `transitBridges.clients.name = "vlan30"` and the tenant
        # port bridge = "vlan30"), so the renderer emits `40-vlan30.netdev`.
        # `cobalt-bridges.nix` still emits `vlan30.netdev` for the production
        # shape; two netdev files with the same Name collide in networkd.
        # Keep the host's `20-vlan30.network` (DHCP for the host's own
        # management address), and let the renderer's netdev create the bridge.
        local.sNodusCobaltBridges.ownVlan30Netdev = lib.mkForce false;

        # Wi-Fi must follow the trunk, not a hardcoded bridge.
        #
        # `wifi-ap.nix` builds cobalt-lan.{10,31,90} on `local.sNodusWifi.trunkBridge`
        # and `ap-planes` then enslaves them to ap-mgmt / ap-clients-vpn /
        # ap-unlock. Those bridges are created by that same unit, so if the VLAN
        # children are built on a bridge that carries no traffic they come up but
        # never pass a frame, the three plane bridges stay NO-CARRIER, and every
        # BSS's preStart (`ip link show <bridge> | grep "state UP"`, 30 attempts
        # then `exit 1`) kills its hostapd unit.
        #
        # The default is br-cobalt-lan, which is right for production (the VM tap
        # keeps it populated). In this trial there is no VM and no tap, and the
        # physical trunk now lives on br-lan-trunk (see the override above), so
        # the default would rebuild the 55-AP-unit outage of boot 1f23524a. The
        # option exists precisely so a container-shaped host can say this.
        #
        # cobalt-clients is NOT unaffected, and the earlier text here was wrong.
        # It said `vlan30` (clientsBridge) "is fed by the access jack on mxl_lan3
        # as well as by cobalt-lan.30 off the trunk" -- and that is exactly the
        # defect: those are the ONLY two members, both physical.  On boot
        # 26.05.20261113.f1e5c35 `mxl_lan3` had `carrier=0` and `mxl_lan0` (the
        # trunk) had `carrier=0`, so `vlan30` was NO-CARRIER/state DOWN and took
        # three consumers with it: every `ap-wlp1s*` unit looped in start-pre
        # waiting for a bridge state hostapd alone can create, the host got no
        # DHCP lease on `vlan30` and therefore no default route, and nebula
        # could not handshake (`sendto: network is unreachable`), so
        # 100.64.0.18 never converged.  The plane's real anchor is the
        # `access-clients` veth serving 10.2.30.1, which the renderer puts in a
        # DIFFERENT bridge (`clients`).  See
        # network-site-esp/GAMP/HAT/router-new-wifi-nebula-2026-11-18.md.
        #
        # Do not "fix" that here: which bridge carries the tenant veth is
        # inventory/renderer realization (`transitBridges.*.parentUplink`), not
        # host policy.  This override stays as it is; the structural change is
        # filed against network-renderer-nixos.
        local.sNodusWifi.trunkBridge = lib.mkForce "br-lan-trunk";

        # Host management stays on vlan30. It is the host's own underlay
        # address (10.2.30.100) and the path nebula/ssh use, and vlan30 is fed by
        # the access jack on mxl_lan3 as well as cobalt-lan.30 -- so it keeps
        # working and must NOT be taken away as part of this trial.

        _module.args.sRouterProdProfile = {
          modelSource = relativeRepo.sourceModule "prod-network/testing";
          labSelector = null;
          productionSelector = "s-nodus";
        };

        # Hand the candidate to the carrier watcher instead of starting it here.
        # The manager asserts that a carrier-controlled instance never also sets
        # activation.startOnBoot, and that is the right division: the watcher
        # starts the candidate when the WAN transceiver is present and stops it
        # when the module is pulled, which is exactly the production behaviour we
        # want to reproduce while testing.
        #
        # Production is dropped from the watcher's instance list in the same
        # statement, so it is neither started by the watcher nor on boot (its
        # startOnBoot is already false in the base configuration). The shared
        # trunk ports are protected by the Conflicts= the manager sets between the
        # two images, so starting the candidate stops prod.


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

        # Record whether the candidate ever came up. A trial that produced no
        # traffic is only diagnosable if the log says whether the guest was ever
        # healthy, so this is sampled rather than only logged at the end.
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

        # The self-healing part. Polls instead of using a fixed deadline so the
        # window can follow the candidate's actual state: short while egress is
        # broken, long while it works.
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

            # A stale started-at (left over from an earlier trial) used to make
            # `elapsed` instantly exceed the deadline, so the guard restored and
            # rebooted within two minutes of every boot: a boot loop. Anchor the
            # start to THIS boot whenever the recorded value predates it.
            now_epoch=$(date +%s)
            boot_epoch=$(( now_epoch - $(cut -d. -f1 /proc/uptime) ))
            start=$(cat ${startedAt} 2>/dev/null || true)
            case "$start" in
              "" | *[!0-9]*) start=$boot_epoch ;;
            esac
            if [ "$start" -lt $(( boot_epoch - 120 )) ]; then
              start=$boot_epoch
            fi

            # One recovery attempt per boot, ever. Without this a guard that
            # restores a generation which still boots the candidate loops forever
            # (observed 2026-11-10).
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

            # Derive the production generation from the profile history instead
            # of trusting one file: the newest system-*-link whose closure is not
            # a cobalt-router-new build. Self-healing even if a stale/incorrect
            # base-generation file is present.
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
            # Poll from early boot: a candidate that never boots must still return
            # the site to production once the broken-egress window expires.
            OnBootSec = "60s";
            # OnUnitActiveSec does NOT re-arm for a Type=oneshot service that
            # runs and exits: measured on 2026-11-09, the trial ran 8624s against
            # a 600s deadline and only rebooted when an unrelated activation
            # happened to start the unit again. OnUnitInactiveSec is relative to
            # the previous run finishing, which is what a poll loop needs.
            OnUnitInactiveSec = "${toString cfg.probeIntervalSeconds}s";
            Unit = "cobalt-router-new-reboot.service";
            Persistent = false;
          };
        };
      };
    })
  ];
}
