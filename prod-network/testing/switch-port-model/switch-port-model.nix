{ lib }:

# Host-as-switch port model -> rendered host network units.
#
# Canonical schema: network-switch-port/v1 (owned by
# network-realization-schema, validated by network-realization-model,
# consumed by network-renderer-nixos). This module is the standalone renderer
# used by the VM proof fixture so the host-as-switch contract can be proven
# end-to-end without the full network-* pipeline in the store.
#
# Input:
#   ports   : attrset port-label -> { role="trunk"|"access"|"unused"; ... }
#             trunk  : { role="trunk"; tagged=[<int>...]; pvid=<int>?; }
#             access : { role="access"; untagged=<int>; pvid=<int>; }
#             unused : { role="unused"; }
#   bridges : attrset int-vlan -> host bridge name (access untagged VLAN binding)
#   vlans   : list of site VLANs (for unknown-VLAN checks)
#
# It produces systemd-networkd netdevs + .network units that:
#   - create every bridge in `bridges`;
#   - create a VLAN child on the trunk parent for every tagged VLAN;
#   - enslave each access port into its rendered bridge (untagged VLAN);
#   - leave unused ports unbridged;
#   - add an always-up dummy member (Kind=dummy, FS-992) to every bridge so the
#     bridge and its VLAN children stay carrier-up independent of physical
#     links.
let
  # Fail closed: every port entry must carry a valid role and VLAN set.
  checkPort =
    vlans: label: port:
    let
      role = port.role or null;
      tagged = port.tagged or [ ];
      untagged = port.untagged or null;
      pvid = port.pvid or null;
      # unknown VLAN (only checked when a site VLAN set is supplied)
      vlanKnown = v: vlans == [ ] || builtins.elem v vlans;
      taggedUnique = builtins.length (lib.unique tagged) == builtins.length tagged;
    in
    if !(builtins.elem role [ "trunk" "access" "unused" ]) then
      throw "switch-port-model: port '${label}' has unknown role '${toString role}'"
    else if role == "unused" then
      if tagged != [ ] || untagged != null then
        throw "switch-port-model: unused port '${label}' must not carry VLANs"
      else
        true
    else if role == "trunk" then
      if tagged == [ ] then
        throw "switch-port-model: trunk port '${label}' must list tagged VLANs"
      else if !taggedUnique then
        throw "switch-port-model: trunk port '${label}' repeats a tagged VLAN"
      else if untagged != null then
        throw "switch-port-model: trunk port '${label}' must not set untagged"
      else if untagged != null && builtins.elem untagged tagged then
        throw "switch-port-model: trunk port '${label}' VLAN ${toString untagged} is both tagged and untagged"
      else if pvid != null && builtins.elem pvid tagged then
        throw "switch-port-model: trunk port '${label}' pvid ${toString pvid} collides with a tagged VLAN"
      else if !(builtins.all vlanKnown tagged) then
        throw "switch-port-model: trunk port '${label}' references an unknown VLAN"
      else
        true
    else if role == "access" then
      if untagged == null then
        throw "switch-port-model: access port '${label}' must declare untagged VLAN"
      else if pvid != untagged then
        throw "switch-port-model: access port '${label}' pvid ${toString pvid} must equal untagged VLAN ${toString untagged}"
      else if !(vlanKnown untagged) then
        throw "switch-port-model: access port '${label}' references unknown untagged VLAN ${toString untagged}"
      else
        true
    else
      true;

  checkPorts = vlans: ports: builtins.all (label: checkPort vlans label ports.${label}) (builtins.attrNames ports);

  # Deterministic, <=15char (IFNAMSIZ), unique-per-bridge dummy member name.
  dummyNameFor =
    bridge:
    let
      digest = builtins.hashString "sha256" bridge;
    in
    "dum-" + builtins.substring 0 10 digest;
in
let
  all = rec
  {
    inherit checkPort checkPorts dummyNameFor;

    # Bridge netdevs. VLAN filtering is enabled so `bridge vlan show` reports the
    # exact per-port VLAN/PVID membership the model declares.
    mkBridgeNetdevs = bridges: builtins.listToAttrs (map
      (bridge: {
        name = "10-${bridge}";
        value = {
          netdevConfig = {
            Name = bridge;
            Kind = "bridge";
          };
          bridgeConfig.VLANFiltering = true;
        };
      })
      bridges);

    # Bridge .network units (always-up, no addresses; bridges are host-private
    # L2 plumbing).
    mkBridgeNetworks =
      bridges:
      builtins.listToAttrs (map
        (bridge: {
          name = "30-${bridge}";
          value = {
            matchConfig.Name = bridge;
            linkConfig = {
              ActivationPolicy = "always-up";
              RequiredForOnline = "no";
            };
            networkConfig = {
              ConfigureWithoutCarrier = true;
              DHCP = "no";
              IPv6AcceptRA = false;
              LinkLocalAddressing = "no";
            };
          };
        })
        bridges);


    # Trunk port: the port is a member of the trunk bridge (`br-lan-trunk`) and
    # publishes exactly the declared tagged VLANs to the bridge's VLAN filtering
    # table. The native/PVID VLAN is untagged (never in the tagged set).
    mkTrunkNetwork =
      { portLabel, tagged, bridge, pvid ? null, ... }:
      {
        "10-${portLabel}" = {
          matchConfig.Name = portLabel;
          linkConfig.RequiredForOnline = "no";
          networkConfig.Bridge = bridge;
          bridgeVLANs = map (vlan: { VLAN = vlan; }) tagged
            ++ (if pvid != null then [{ VLAN = pvid; PVID = pvid; EgressUntagged = pvid; }] else [ ]);
        };
      };

    # Trunk VLAN children: on the parent port, one vlan netdev per tagged VLAN
    # (parent.vlan). systemd-networkd needs netdevConfig + vlanConfig in the same
    # .netdev unit.
    mkTrunkVlanNetdevs =
      { parent, tagged, ... }:
      builtins.listToAttrs (map
        (vlan: {
          name = "11-${parent}-${toString vlan}";
          value = {
            netdevConfig = {
              Name = "${parent}.${toString vlan}";
              Kind = "vlan";
            };
            vlanConfig.Id = vlan;
          };
        })
        tagged);

    mkTrunkVlanNetworks =
      { parent, tagged, bridge, ... }:
      builtins.listToAttrs (map
        (vlan: {
          name = "21-${parent}-${toString vlan}";
          value = {
            matchConfig.Name = "${parent}.${toString vlan}";
            linkConfig = {
              ActivationPolicy = "always-up";
              RequiredForOnline = "no";
            };
            networkConfig = {
              Bridge = bridge;
              ConfigureWithoutCarrier = true;
              LinkLocalAddressing = "no";
              IPv6AcceptRA = false;
            };
            bridgeVLANs = [
              {
                VLAN = vlan;
                PVID = vlan;
                EgressUntagged = vlan;
              }
            ];
          };
        })
        tagged);

    # Access port: .network enslaving the port to its rendered bridge (untagged
    # VLAN of the access port). The declared untagged VLAN/PVID is published to
    # the bridge's VLAN filtering table. Never a bridge for unused ports.
    mkAccessNetwork =
      { portLabel, bridge, untagged, ... }:
      {
        "10-${portLabel}" = {
          matchConfig.Name = portLabel;
          linkConfig.RequiredForOnline = "no";
          networkConfig.Bridge = bridge;
          bridgeVLANs = [
            {
              VLAN = untagged;
              PVID = untagged;
              EgressUntagged = untagged;
            }
          ];
        };
      };

    # Unused port: realized but inert (no bridge, no address).
    mkUnusedNetwork = portLabel: {
      "10-${portLabel}" = {
        matchConfig.Name = portLabel;
        linkConfig.RequiredForOnline = "no";
        networkConfig = { };
      };
    };

    # Top-level: render the whole host network config for ONE switch's port map.
    # Fails closed on any invalid port and on an access VLAN with no bridge.
    renderHostNetwork =
      { ports
      , bridges
      , vlans ? [ ]
      , trunkParent ? null
      , trunkBridge
      }:
      let
        checked =
          if ports == { } then
            throw "switch-port-model: empty port map (no topology)"
          else
            checkPorts vlans ports;
        portLabels = builtins.attrNames ports;
        trunkLabels = builtins.filter (l: (ports.${l}.role or null) == "trunk") portLabels;
        accessLabels = builtins.filter (l: (ports.${l}.role or null) == "access") portLabels;
        unusedLabels = builtins.filter (l: (ports.${l}.role or null) == "unused") portLabels;

        bridgeList = lib.unique (builtins.attrValues bridges ++ [ trunkBridge ]);

        # Access ports map to their rendered bridge (untagged VLAN).
        accessBridgeFor = label:
          let
            vlan = ports.${label}.untagged;
          in
          if bridges ? ${toString vlan} then bridges.${toString vlan}
          else throw "switch-port-model: access port '${label}' untagged VLAN ${toString vlan} has no rendered bridge";

        netdevs = (all.mkBridgeNetdevs bridgeList);

        networks =
          (all.mkBridgeNetworks bridgeList)
          // (builtins.foldl'
            (acc: l: acc // all.mkTrunkNetwork {
              portLabel = l;
              tagged = ports.${l}.tagged;
              bridge = trunkBridge;
              pvid = ports.${l}.pvid or null;
            })
            { }
            trunkLabels)
          // (builtins.foldl'
            (acc: l: acc // all.mkAccessNetwork {
              portLabel = l;
              bridge = accessBridgeFor l;
              untagged = ports.${l}.untagged;
            })
            { }
            accessLabels)
          // (builtins.foldl' (acc: l: acc // all.mkUnusedNetwork l) { } unusedLabels);

        # The trunk bridge master carries the VLAN filtering table for every
        # tagged VLAN (VLAN filtering needs the VLAN on the master as well as the
        # port).
        trunkTaggedVlans = lib.unique (
          lib.concatMap (l: ports.${l}.tagged or [ ]) (builtins.filter (l: (ports.${l}.role or null) == "trunk") portLabels)
        );
        trunkMasterKey = "30-${trunkBridge}";
        networksWithMaster =
          networks
          // (lib.optionalAttrs (trunkTaggedVlans != [ ]) {
            ${trunkMasterKey} = (networks.${trunkMasterKey} or (builtins.head (builtins.attrValues networks)))
            // { bridgeVLANs = map (vlan: { VLAN = vlan; }) trunkTaggedVlans; };
          });

        # One always-up dummy member per bridge (FS-992).
        dummyUnits = builtins.listToAttrs (map
          (bridge: {
            name = bridge;
            value =
              let
                d = dummyNameFor bridge;
              in
              {
                netdev = {
                  "15-${d}" = {
                    netdevConfig = {
                      Name = d;
                      Kind = "dummy";
                    };
                  };
                };
                network = {
                  "25-${d}" = {
                    matchConfig.Name = d;
                    linkConfig = {
                      ActivationPolicy = "always-up";
                      RequiredForOnline = "no";
                    };
                    networkConfig = {
                      Bridge = bridge;
                      ConfigureWithoutCarrier = true;
                      DHCP = "no";
                      IPv6AcceptRA = false;
                      LinkLocalAddressing = "no";
                    };
                  };
                };
              };
          })
          bridgeList);

        dummyNetdevs = builtins.foldl' (acc: x: acc // x.netdev) { } (builtins.attrValues dummyUnits);
        dummyNetworks = builtins.foldl' (acc: x: acc // x.network) { } (builtins.attrValues dummyUnits);
      in
      builtins.seq checked {
        netdevs = netdevs // dummyNetdevs;
        networks = networksWithMaster // dummyNetworks;
      };
  };
in
all
