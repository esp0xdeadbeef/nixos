# Host-side attachment of a container's WAN veth to the provider bridge.
#
# WHY THIS EXISTS
# ---------------
# In the container shape the core reaches the provider over a veth pair:
#
#   host  cor-wan-eca  <--veth-->  container core:wan  --> br-cobalt-wan
#                                                        --> eth1.300 (VLAN 300)
#                                                        --> eth1 (provider)
#
# The container side is rendered and configured (it runs DHCP on `wan`). The
# HOST side is the renderer's job: `network-renderer-nixos` derives
# `extraVeths.<hostveth>.hostBridge` from the platform binding's
# `interfaceBridges` and emits `40-<hostveth>.network` with that `Bridge=`.
#
# On s-nodus 2026-12-01 it did neither. Measured:
#
#   host link cor-wan-eca:  qdisc noop, state DOWN, no master
#   networkctl status cor-wan-eca:
#     Network File: n/a
#     State: off (unmanaged)
#   grep -rl cor-wan /etc/systemd/network/   -> (empty)
#
# so the container's `wan` had NO-CARRIER, no address and no default route: the
# site had no upstream at all while every unit reported healthy. That is the
# 2026-11-10 / 2026-11-18 signature again -- a plane attached by nothing, next
# to a unit that says "active (exited) success".
#
# ALERT FIRST, INJECT ONLY AS A FALLBACK
# --------------------------------------
# The renderer is the owning layer, so this module does NOT quietly compensate
# for it:
#
#   1. it inspects the rendered configuration for the attachment the renderer
#      is supposed to have produced (`containers.core.hostBridge`, an
#      `extraVeths.*.hostBridge`, or a `Bridge=br-cobalt-wan` networkd unit for
#      the host veth);
#   2. if that is present, it does nothing at all -- no unit, no warning;
#   3. if it is MISSING, it emits a build-time warning naming the renderer as
#      the owner and the exact defect class, and only then injects the
#      host-side unit so a trial boot is not dark.
#
# The warning is the deliverable; the injection exists so the trial can run
# while the renderer gap is open. Set `injectWhenRendererMissing = false` to
# get the alert alone (that is the setting to use once the platform is fixed,
# so a future regression is reported instead of masked).
#
# HOW IT FINDS THE RIGHT LINK
# ---------------------------
# A veth pair is identified by (host link iflink) == (peer ifindex inside the
# container netns). The NAME is not used, for the reason `ap-plane-anchors`
# records: a static unit named `40-cor-wan-eca` only works while that exact
# hash suffix survives, and `eca` is the first three characters of
# `sha256("core:wan:wan")`. The name is a derived fact, so it is discovered,
# not declared.
#
# The container netns is entered with `nixos-container run`, not `nsenter -t
# <MainPID>`, because MainPID is the parent and shows the HOST netns.
#
# IDEMPOTENCE
# -----------
# This unit moves a link's master. Per network-site-esp AGENTS.md defect 14, a
# mutating unit must accept its own output as evidence of success: once
# anchored the link is on `bridge`, so "already on the bridge" is a success and
# running it twice must be a no-op.
{ config, lib, pkgs, ... }:

let
  cfg = config.local.sNodusWanAnchor;

  # Only touch `containers.<name>` when this module is actually enabled. Reading
  # the container option instantiates the freeform container submodule the
  # GAMP renderers populate, so an UNCONDITIONAL lookup forces the whole
  # renderer pipeline even on a host where `local.sNodusWanAnchor.enable` is
  # false and no such container exists. With the trial specialisation disabled
  # that lookup made `nixosConfigurations.s-nodus` fail evaluation with the
  # renderer's fail-closed `FS-310-HDS-010-SDS-010-SMS-110: the bundle publishes
  # no 'canonicalFirewallRules'` -- from a container the host never runs. Gate
  # the lookup on `cfg.enable` so a disabled anchor costs nothing to evaluate.
  containerCfg = if cfg.enable then (config.containers.${cfg.container} or null) else null;

  # What the renderer produced.
  #
  # `hostBridge` stands alone: systemd-nspawn attaches the PRIMARY veth via
  # `--network-bridge=`, so that one really does enslave the link.
  rendererPrimaryBridge = if containerCfg != null then containerCfg.hostBridge else null;

  # Per-interface veths, and which of them CLAIM our bridge.
  #
  # These claims do NOT count as an attachment, and that is the whole point of
  # this module's alert. On s-nodus 2026-12-01 the rendered configuration had
  #
  #   containers.core.extraVeths."cor-wan-eca".hostBridge = "br-cobalt-wan"
  #
  # -- present, correct, and ineffective: the booted link was `qdisc noop`,
  # `state DOWN`, `master none`, `networkctl` -> `State: off (unmanaged)`. So
  # the option is a claim about the intended topology, not a mechanism that
  # attaches an extra veth's host side. Only the rendered `40-<veth>.network`
  # unit (or the primary `hostBridge`) actually does it.
  rendererVeths = if containerCfg != null then containerCfg.extraVeths or { } else { };

  # Only veths that NAME this interface count. Without the `hasInfix` term, any
  # veth claiming the bridge satisfied the check for every interface, so a
  # binding for a different interface would suppress the alert for this one.
  claimingVeths = builtins.filter
    (
      name:
      (rendererVeths.${name}.hostBridge or null) == cfg.bridge && lib.hasInfix cfg.interface name
    )
    (builtins.attrNames rendererVeths);

  bindingClaimsAttachment = claimingVeths != [ ];

  # The rendered artifact that actually enslaves a host-side veth: a networkd
  # unit whose Bridge is the provider bridge and whose match name is the host
  # veth (`cor-wan-eca`). Emitted by network-renderer-nixos flake.nix from
  # containerBridges.vethAttachments.
  #
  # The `hasInfix` test is a name heuristic; it is the artifact check, not the
  # primary signal, and `eth1.300` cannot match because the provider tag does not
  # carry the container-side interface name.
  rendererNetworkdAttachment =
    lib.any
      (
        unit:
        (unit.networkConfig.Bridge or null) == cfg.bridge
        && lib.hasInfix cfg.interface (unit.matchConfig.Name or "")
      )
      (builtins.attrValues config.systemd.network.networks);

  rendererAttached = rendererPrimaryBridge == cfg.bridge || rendererNetworkdAttachment;

  # The user-facing rule: the ATTRIBUTES decide whether the fallback runs.
  #
  #   attributes present -> the renderer stated the attachment; do NOT inject.
  #   attributes missing -> inject the host-side unit as a fallback.
  #
  # `extraVeths.<key>.hostBridge` counts as present only when the key is not the
  # bare interface name, because that is the one form NixOS cannot act on: its
  # `preStart` runs `ip link set dev <key> master <bridge>`, and `<key>` must be
  # the host-side veth name. A key of `wan` asks the host to enslave a link
  # called `wan`, which does not exist on the host; the real one is hash-named
  # (`cor-wan-eca`). That form is the 2026-11-10 defect and it is NOT an
  # attachment even though the option is set.
  bareNameBindings = builtins.filter (name: name == cfg.interface) (builtins.attrNames rendererVeths);

  attributesMissing =
    rendererPrimaryBridge != cfg.bridge
    && (claimingVeths == [ ] || builtins.length claimingVeths == builtins.length bareNameBindings);

  alertMissing =
    "FS-770-HDS-010-SDS-010-SMS-010: CONTAINER_WAN_VETH_UNATTACHED [platform-binding]: "
    + "the renderer did not attach ${cfg.container}:${cfg.interface} to host bridge "
    + "'${cfg.bridge}'. "
    + "Without it the host veth stays qdisc noop / unmanaged / unmastered and the "
    + "container's ${cfg.interface} has no carrier, no lease and no default route, "
    + "so the site has no upstream at all while every unit reports healthy. "
    + "Owner: network-renderer-nixos "
    + "(s88/ControlModule/render/container-bridges.nix -> flake.nix 40-<veth>.network). "
    + (
      if cfg.injectWhenRendererMissing then
        "local.sNodusWanAnchor is injecting the host-side attachment as a fallback "
        + "so the trial can run; remove the fallback once the renderer emits it."
      else
        "local.sNodusWanAnchor.injectWhenRendererMissing is false, so nothing was "
        + "injected: the WAN veth is expected to stay unattached until the renderer "
        + "is fixed."
    );

  # Present, but nothing rendered acts on it. This is a different defect from
  # "missing" and it must not be silent: on the 2026-12-01 boot the attribute was
  # present and the link was still `qdisc noop` with `master none`. Reporting it
  # separately keeps the injection rule honest (attributes were not missing, so
  # nothing is injected) while still naming the owner.
  alertClaimedNotEffective =
    "FS-770-HDS-010-SDS-010-SMS-010: CONTAINER_WAN_VETH_CLAIMED_NOT_EFFECTIVE "
    + "[platform-binding]: the renderer set "
    + "${lib.concatStringsSep ", " (map (v: "containers.${cfg.container}.extraVeths.\"${v}\".hostBridge") claimingVeths)} "
    + "= '${cfg.bridge}', but emitted no 40-<hostveth>.network unit and no primary "
    + "hostBridge, and the boot measured on s-nodus 2026-12-01 had the host veth at "
    + "qdisc noop / master none. The binding is a claim; the networkd unit is the "
    + "artifact that acts on it. Nothing was injected, because the attributes were "
    + "not missing. Verify `ip link show master ${cfg.bridge}` on the next boot; if "
    + "the veth is absent, set local.sNodusWanAnchor.injectWhenRendererMissing and "
    + "report this to network-renderer-nixos (flake.nix 40-<veth>.network).";
in
{
  options.local.sNodusWanAnchor = {
    enable = lib.mkEnableOption ''
      attach a container's WAN veth to the host bridge that carries the
      provider (container shape only; the VM shape gets a QEMU tap instead)''
    ;

    bridge = lib.mkOption {
      type = lib.types.str;
      default = "br-cobalt-wan";
      description = ''
        Host bridge that carries the provider link. Must exist: a bridge that
        nothing creates is a renderer/host disagreement, and the injected unit
        fails closed rather than silently doing nothing (AGENTS.md defect 12).
      '';
    };

    container = lib.mkOption {
      type = lib.types.str;
      default = "core";
      description = "Container whose WAN interface is the core boundary.";
    };

    interface = lib.mkOption {
      type = lib.types.str;
      default = "wan";
      description = ''
        The interface NAME inside the container. Safe to name because it is
        rendered from the model (`uplinks.wan`); the *host* side is hash-derived
        and is therefore discovered.
      '';
    };

    forceInject = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Inject the host-side anchor even when the renderer DID state the
        attachment (`extraVeths.*.hostBridge = bridge`). Off by default, so the
        behaviour is "alert when the renderer is wrong, inject only when the
        attributes are missing". Turn it on to make a trial boot egress while
        `CONTAINER_WAN_VETH_CLAIMED_NOT_EFFECTIVE` is still being fixed in the
        renderer; the warning is emitted either way.
      '';
    };

    injectWhenRendererMissing = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Inject the host-side anchor when the renderer produced no attachment.
        The warning is emitted either way; this only controls the fallback.
        Set to false once the renderer attaches the veth, so a regression is
        reported rather than silently masked by this unit.
      '';
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        warnings =
          lib.optional attributesMissing alertMissing
          ++ lib.optional (!attributesMissing && !rendererAttached) alertClaimedNotEffective;
      }

      (lib.mkIf ((attributesMissing || cfg.forceInject) && cfg.injectWhenRendererMissing) {
        systemd.services.wan-anchor = {
          description = "Enslave ${cfg.container}:${cfg.interface} into ${cfg.bridge}";

          # `after` only. `wants` must not pull the container in: a boot that
          # does not define it would otherwise start it (see ap-plane-anchors).
          after = [ "container@${cfg.container}.service" ];
          wantedBy = [ "multi-user.target" ];

          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            # The container comes up late and may be recreated; anchor whenever
            # it appears. A container that is not up yet exits non-zero and
            # retries.
            Restart = "on-failure";
            RestartSec = 15;
          };

          # `nixos-container` lives in the system profile, not in
          # `config.nix.package`. Omitting it made ap-plane-anchors' discovery
          # subshell die with `command not found` while reporting "no veth
          # found" (AGENTS.md defect 14).
          path = [
            pkgs.iproute2
            pkgs.gnused
            pkgs.gnugrep
            pkgs.gawk
            pkgs.coreutils
            pkgs.nixos-container
            config.nix.package
          ];

          script = ''
            set -euo pipefail

            bridge=${lib.escapeShellArg cfg.bridge}
            ct=${lib.escapeShellArg cfg.container}
            want=${lib.escapeShellArg cfg.interface}

            if ! ip link show dev "$bridge" >/dev/null 2>&1; then
              echo "wan-anchor: $bridge does not exist; refusing to report success" >&2
              exit 1
            fi

            # The interface index of `want` INSIDE the container netns. Do not
            # swallow this error: an empty index has two different causes (no
            # such interface, or the command is missing) and they must not look
            # alike.
            if ! out=$(nixos-container run "$ct" -- ip -o link show "$want" 2>&1); then
              echo "wan-anchor: cannot read $ct:$want: $out" >&2
              exit 1
            fi
            idx=$(printf '%s\n' "$out" | sed -n 's/^\([0-9]\{1,\}\): .*/\1/p' | head -1)
            if [ -z "$idx" ]; then
              echo "wan-anchor: $want has no index in $ct: $out" >&2
              exit 1
            fi

            find_host_veth() {
              local cand
              for cand in /sys/class/net/*; do
                [ -r "$cand/iflink" ] || continue
                [ "$(cat "$cand/iflink" 2>/dev/null)" = "$idx" ] || continue
                basename "$cand"
              done
            }

            cands=$(find_host_veth)
            if [ -z "$cands" ]; then
              echo "wan-anchor: no host veth peers $ct:$want (ifindex $idx)" >&2
              exit 1
            fi

            for veth in $cands; do
              master=$(ip -d link show dev "$veth" 2>/dev/null \
                         | sed -n 's/.* master \([^ ]*\) .*/\1/p' | head -1)
              if [ "$master" = "$bridge" ]; then
                # Already anchored: our own output is the evidence of success.
                ip link set dev "$veth" up
                echo "wan-anchor: $veth already on $bridge"
                continue
              fi
              if [ -n "$master" ]; then
                echo "wan-anchor: $veth is on '$master', not $bridge; moving it" >&2
              fi
              ip link set dev "$veth" master "$bridge"
              ip link set dev "$veth" up
              echo "wan-anchor: $veth -> $bridge"
            done

            # Verify, rather than trust the exit status of `ip link set`: a
            # silently ignored master change is exactly how this defect stayed
            # invisible.
            for veth in $cands; do
              master=$(ip -d link show dev "$veth" 2>/dev/null \
                         | sed -n 's/.* master \([^ ]*\) .*/\1/p' | head -1)
              if [ "$master" != "$bridge" ]; then
                shown=$master
                [ -n "$shown" ] || shown=none
                echo "wan-anchor: $veth is still on '$shown' after enslavement" >&2
                exit 1
              fi
            done
          '';
        };
      })
    ]
  );
}
