# Host-side attachment of a container's WAN veth to the provider bridge.
#
# The renderer owns the host-veth attachment (FS-770): network-renderer-nixos
# derives `extraVeths.<hostveth>.hostBridge` from the platform binding and
# emits `40-<hostveth>.network` with `Bridge=<provider bridge>`. This module
# keeps the fail-closed alert for a renderer regression and never injects a
# duplicate host-side unit; it discovers the host veth by iflink only while
# inspecting the rendered configuration.
{ config, lib, ... }:

let
  cfg = config.local.sNodusWanAnchor;

  # Only touch `containers.<name>` when this module is actually enabled. Reading
  # the container option instantiates the freeform container submodule the
  # GAMP renderers populate, so an unconditional lookup would force the whole
  # renderer pipeline even on a host where the anchor is disabled.
  containerCfg = if cfg.enable then (config.containers.${cfg.container} or null) else null;

  rendererPrimaryBridge = if containerCfg != null then containerCfg.hostBridge else null;

  rendererVeths = if containerCfg != null then containerCfg.extraVeths or { } else { };

  # Only veths that NAME this interface count; otherwise a binding for a
  # different interface would suppress the alert for this one.
  claimingVeths = builtins.filter
    (
      name:
      (rendererVeths.${name}.hostBridge or null) == cfg.bridge && lib.hasInfix cfg.interface name
    )
    (builtins.attrNames rendererVeths);

  # The rendered artifact that actually enslaves a host-side veth: a networkd
  # unit whose Bridge is the provider bridge and whose match name is the host
  # veth (`cor-wan-eca`). Emitted by network-renderer-nixos flake.nix from
  # containerBridges.vethAttachments.
  rendererNetworkdAttachment =
    lib.any
      (
        unit:
        (unit.networkConfig.Bridge or null) == cfg.bridge
        && lib.hasInfix cfg.interface (unit.matchConfig.Name or "")
      )
      (builtins.attrValues config.systemd.network.networks);

  rendererAttached = rendererPrimaryBridge == cfg.bridge || rendererNetworkdAttachment;

  bareNameBindings = builtins.filter (name: name == cfg.interface) (builtins.attrNames rendererVeths);

  attributesMissing =
    rendererPrimaryBridge != cfg.bridge
    && (claimingVeths == [ ] || builtins.length claimingVeths == builtins.length bareNameBindings);

  alertMissing =
    "FS-770: CONTAINER_WAN_VETH_UNATTACHED [platform-binding]: "
    + "the renderer did not attach ${cfg.container}:${cfg.interface} to host bridge "
    + "'${cfg.bridge}'. "
    + "Without it the host veth stays qdisc noop / unmanaged / unmastered and the "
    + "container's ${cfg.interface} has no carrier, no lease and no default route, "
    + "so the site has no upstream at all while every unit reports healthy. "
    + "Owner: network-renderer-nixos "
    + "(s88/ControlModule/render/container-bridges.nix -> flake.nix 40-<veth>.network). "
    + "local.sNodusWanAnchor is alert-only and does not inject a host-side fallback; "
    + "fix the renderer/platform binding instead.";

  alertClaimedNotEffective =
    "FS-770: CONTAINER_WAN_VETH_CLAIMED_NOT_EFFECTIVE [platform-binding]: the renderer set "
    + "${lib.concatStringsSep ", " (map (v: "containers.${cfg.container}.extraVeths.\"${v}\".hostBridge") claimingVeths)} "
    + "= '${cfg.bridge}', but emitted no 40-<hostveth>.network unit and no primary "
    + "hostBridge, so the binding is only a claim and does not enslave the host veth. "
    + "Nothing is injected; report this to network-renderer-nixos (flake.nix "
    + "40-<veth>.network).";
in
{
  options.local.sNodusWanAnchor = {
    enable = lib.mkEnableOption ''
      alert when a container's WAN veth is not attached to the host bridge that
      carries the provider (container shape only; the VM shape gets a QEMU tap)''
    ;

    bridge = lib.mkOption {
      type = lib.types.str;
      default = "br-cobalt-wan";
      description = "Host bridge that carries the provider link.";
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
        and is therefore discovered, not declared.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    warnings =
      lib.optional attributesMissing alertMissing
      ++ lib.optional (!attributesMissing && !rendererAttached) alertClaimedNotEffective;
  };
}
