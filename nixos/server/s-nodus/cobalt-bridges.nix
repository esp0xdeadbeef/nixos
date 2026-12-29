{ config, lib, pkgs, ... }:

# Cobalt physical-port platform binding for the container-hosted router on
# s-nodus (Banana Pi BPI-R4 Pro 4E).
#
# This file owns ONLY the hardware-to-rendered-bridge map. The renderer creates
# every bridge, VLAN child and trunk member (`br-lan-trunk` on `mxl_lan0`,
# `br-cobalt-wan`, transit bridges `vlan30`, `iot`, `clients-vpn`, `mgmt`,
# `unlock`, ...), each with its always-up dummy member (FS-992). No bridge or
# carrier workaround lives here:
#
#   mxl_lan0 -> renderer-owned trunk uplink (mxl_lan0 enslaved to br-lan-trunk)
#   mxl_lan1 -> rendered iot bridge (VLAN 50, untagged access)
#   mxl_lan2 -> rendered iot bridge (VLAN 50, untagged access; bench)
#   mxl_lan3 -> rendered vlan30 bridge (VLAN 30, untagged clients access)
#   lan5     -> inert management jack (host management rides rendered mgmt/VLAN10)
#   eth1     -> renderer-owned WAN uplink (br-cobalt-wan)
#
# Port physicality/roles come from ./lan-port-map.nix; the rendered bridge names
# are realization facts from the cobalt inventory. This adds no network meaning
# (trunk/VLAN/service semantics live in the canonical realization bundle).
let
  portMap = import ./lan-port-map.nix { inherit lib; };

  # Access VLANs the cobalt host terminates are rendered as transit bridges.
  accessBridgeByVlan = {
    "30" = "vlan30";
    "50" = "iot";
  };

  bridgeForAccessPort =
    p:
    let
      vlan = toString (p.vlan or "");
    in
      accessBridgeByVlan.${vlan} or (throw
        "cobalt-bridges: physical port '${p.label}' access VLAN '${vlan}' has no rendered cobalt bridge binding"
      );

  # Physical ports owned by the renderer (uplink parents) must not get a
  # competing host .network unit: systemd applies only the first matching
  # network file, so a 10-* rule would shadow the rendered 20-* rule.
  rendererOwnedPorts = [ "mxl_lan0" "eth1" ];

  # Every physical jack gets a networkd rule unless the renderer owns it.
  mkPortNetwork = p:
    if builtins.elem p.label rendererOwnedPorts then
      null
    else if p.role == "trunk" || p.role == "access" then
      lib.nameValuePair "10-${p.label}"
        {
          matchConfig.Name = p.label;
          linkConfig.RequiredForOnline = "no";
          networkConfig.Bridge =
            if p.role == "trunk" then
              throw "cobalt-bridges: trunk port '${p.label}' must be owned by the rendered uplink (rendererOwnedPorts)"
            else
              bridgeForAccessPort p;
        }
    else
    # Management/unused jacks stay realized but inert: no bridge and no
    # address. Host management is bound by the renderer to mgmt (VLAN 10).
      lib.nameValuePair "10-${p.label}" {
        matchConfig.Name = p.label;
        linkConfig.RequiredForOnline = "no";
        networkConfig = { };
      };

  managedPorts =
    portMap.ports
    ++ [{ label = portMap.mgmtLabel; role = "management"; }];

  lanNetworks = builtins.listToAttrs (
    lib.filter (entry: entry != null) (map mkPortNetwork managedPorts)
  );
in
{
  config = {
    systemd.network.enable = true;
    networking.useNetworkd = true;
    networking.useDHCP = false;

    # Bind only the access jacks to the rename-bound rendered bridges. All
    # bridge netdevs, VLAN children, uplink parent rules and addresses come
    # from network-renderer-nixos (cobalt-router.nix / cobalt-router-renderers).
    systemd.network.networks = lanNetworks;

    # The bridges are host-private L2 plumbing; no host firewall/nat on them.
    networking.firewall.checkReversePath = false;
  };
}
