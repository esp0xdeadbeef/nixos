# Declarative edge egress derived from the Nebula cluster registry.
#
# A host that faces the public internet and may forward mail/DNS traffic into
# a trust-zone cluster derives `networking.nat.internalInterfaces` and the
# related POSTROUTING MASQUERADE rules from the `tunDevice` of every enabled
# cluster instance that has `edgeEgress = true`. Zones that are absent,
# disabled or leave `edgeEgress` at its fail-closed default produce no rules.
#
# `edgeEgress` is a per-zone intent flag on `local.network.nebula-clusters`;
# the per-zone tun device and the ports are realization facts. prod can never
# opt in: the registry asserts this and the owner module (nebula-cluster.nix)
# fails the evaluation before any rule is rendered.
{ config, lib, profiles, ... }:
let
  cfg = config.local.network.nebula-clusters;
  enabledEdgeZones = lib.filterAttrs
    (
      _: instance: instance.enable && instance.edgeEgress
    )
    cfg;
  tunDevices = map (name: (profiles.nixos.network.nebula-clusters.${name}).tunDevice) (
    builtins.attrNames enabledEdgeZones
  );

  masqueradeFor = iface: ''
    iptables -t nat -C POSTROUTING -o ${iface} -p tcp -m multiport --dports 25,465,587,993,143 -j MASQUERADE 2>/dev/null ||
      iptables -t nat -A POSTROUTING -o ${iface} -p tcp -m multiport --dports 25,465,587,993,143 -j MASQUERADE
    iptables -t nat -C POSTROUTING -o ${iface} -p udp --dport 5353 -j MASQUERADE 2>/dev/null ||
      iptables -t nat -A POSTROUTING -o ${iface} -p udp --dport 5353 -j MASQUERADE
    iptables -t nat -C POSTROUTING -o ${iface} -p tcp --dport 5353 -j MASQUERADE 2>/dev/null ||
      iptables -t nat -A POSTROUTING -o ${iface} -p tcp --dport 5353 -j MASQUERADE
  '';
in
{
  config = lib.mkIf (tunDevices != [ ]) {
    assertions = [
      {
        assertion = !(enabledEdgeZones ? prod);
        message = "local.network.nebula-clusters: edgeEgress on prod is forbidden (URS-83 / prodOffline); prod must stay without internet egress.";
      }
    ];

    # The zone's overlay is an internal interface for the router-owned NAT
    # ruleset; replies come back through conntrack without hand-written nft.
    networking.nat.internalInterfaces = lib.mkAfter tunDevices;

    networking.firewall.extraCommands = lib.mkAfter (lib.concatMapStrings masqueradeFor tunDevices);
  };
}
