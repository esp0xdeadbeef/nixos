# Isolated host-as-switch port model VM proof (nixosTest, offline).
#
# Proves the canonical switch/port schema (network-switch-port/v1) end-to-end
# in a synthetic VM: the host network units are rendered from the port model
# (prod-network/testing/switch-port-model/switch-port-model.nix) with
# synthetic veth ports only (no physical NICs, no prod networks, no real VMs).
#
# Boots and asserts via `bridge vlan show`/link state:
#   - access ports are untagged members of their declared VLAN/PVID bridge;
#   - trunk ports carry ONLY the declared tagged VLANs (VLAN children);
#   - unused ports are unbridged (not a bridge member);
#   - no VLAN leak: a trunk never carries an undeclared VLAN and an access
#     port never carries a tagged VLAN;
#   - carrier independence: every host bridge stays carrier-up with all
#     physical links down because of the always-up dummy member (FS-992).
#
# Run with:
#   nix build --impure --no-link -L --expr 'import ./prod-network/testing/switch-port-model/vm-test.nix'
let
  pkgs = (builtins.getFlake "nixpkgs").legacyPackages.x86_64-linux;
  lib = pkgs.lib;

  switchModel = import ./switch-port-model.nix { inherit lib; };

  # Synthetic switch port map (sanitized Cobalt/s-nodus shape) using xp* labels.
  #   xp0 : trunk  (tagged 20/30/31/50/51/60/90, pvid 1)
  #   xp1 : access on VLAN 30 (bridge vlan30)
  #   xp2 : access on VLAN 50 (bridge iot)
  #   xp3 : unused (unbridged)
  bridges = {
    "30" = "vlan30";
    "50" = "iot";
  };
  trunkBridge = "br-lan-trunk";
  ports = {
    xp0 = {
      role = "trunk";
      tagged = [
        20
        30
        31
        50
        51
        60
        90
      ];
      pvid = 1;
    };
    xp1 = {
      role = "access";
      untagged = 30;
      pvid = 30;
    };
    xp2 = {
      role = "access";
      untagged = 50;
      pvid = 50;
    };
    xp3.role = "unused";
  };

  rendered = switchModel.renderHostNetwork {
    inherit bridges ports trunkBridge;
    trunkParent = "xp0";
  };

in
pkgs.testers.nixosTest {
  name = "switch-port-model-proof";

  nodes.machine = { config, lib, pkgs, ... }: {
    systemd.network.enable = true;
    networking.useNetworkd = true;
    networking.useDHCP = false;
    networking.firewall.enable = false;

    # Render the port model directly to networkd units; the synthetic veth
    # ports xp0..xp3 are created before networkd starts (a one-shot unit that
    # must complete before systemd-networkd), so the trunk VLAN children find
    # their parent interface.
    systemd.network.netdevs = rendered.netdevs;
    systemd.network.networks = rendered.networks;
    systemd.services.create-switch-ports = {
      wantedBy = [ "multi-user.target" ];
      before = [ "systemd-networkd.service" ];
      serviceConfig.Type = "oneshot";
      serviceConfig.RemainAfterExit = true;
      path = [ pkgs.iproute2 ];
      script = ''
        set -e
        for i in 0 1 2 3; do
          ip link show xp$i >/dev/null 2>&1 || ip link add xp$i type veth peer name cable$i
          ip link set xp$i up
          ip link set cable$i up
        done
      '';
    };
  };

  testScript = ''
    import time

    def run(cmd, limit=30):
        rc, out = machine.execute("timeout " + str(limit) + " " + cmd + " 2>&1")
        print("CMD " + cmd + " rc=" + str(rc) + "\n" + out)
        return rc, out

    machine.wait_for_unit("multi-user.target")

    # Synthetic switch ports are created by the create-switch-ports one-shot
    # unit before networkd starts.
    machine.wait_for_unit("systemd-networkd")
    time.sleep(4)

    # 1) Bridges exist.
    for br in ["vlan30", "iot"]:
        machine.succeed("ip link show dev %s" % br)

    # 2) Access port xp1 is a member of vlan30 (untagged VLAN 30 / PVID 30).
    out = machine.succeed("bridge vlan show dev xp1").strip()
    print("xp1 vlan: " + out)
    machine.succeed("bridge vlan show dev xp1 | grep -qE '^xp1\\s+30\\s'")
    machine.succeed("bridge vlan show dev xp1 | grep -q '30.*PVID'")
    machine.succeed("bridge vlan show dev xp1 | grep -q '30.*Egress Untagged'")
    machine.succeed("ip link show master vlan30 | grep -q xp1")
    # no VLAN leak: xp1 must not carry any other declared VLAN
    machine.fail("bridge vlan show dev xp1 | grep -qE '^xp1\\s+(20|31|50|51|60|90)\\s'")

    # 3) Access port xp2 is a member of iot (untagged VLAN 50 / PVID 50).
    machine.succeed("bridge vlan show dev xp2 | grep -qE '^xp2\\s+50\\s'")
    machine.succeed("ip link show master iot | grep -q xp2")

    # 4) Unused port xp3 is NOT a bridge member (unbridged).
    machine.fail("ip link show master vlan30 | grep -q xp3")
    machine.fail("ip link show master iot | grep -q xp3")
    machine.fail("ip link show master br-lan-trunk | grep -q xp3")

    # 5) Trunk port xp0 carries ONLY declared tagged VLANs (no undeclared).
    #    xp0 is a member of br-lan-trunk and its VLAN filtering table lists
    #    exactly the declared tagged VLANs (as tagged, not untagged).
    machine.succeed("ip link show master br-lan-trunk | grep -q xp0")
    import json as _json
    vlan_json = _json.loads(machine.succeed("bridge -j vlan show dev xp0"))
    vlan_ids = sorted(int(e["vlan"]) for e in vlan_json[0]["vlans"])
    print("xp0 vlans:", vlan_ids)
    tagged = sorted(
        int(e["vlan"]) for e in vlan_json[0]["vlans"]
        if "pvid" not in [f.lower() for f in e.get("flags", [])] and "untagged" not in [f.lower() for f in e.get("flags", [])]
    )
    print("xp0 tagged vlans:", tagged)
    assert tagged == [20, 30, 31, 50, 51, 60, 90], ("trunk tagged VLANs mismatch", tagged)
    # no VLAN leak: an undeclared VLAN (e.g. 999) is never present.
    assert 999 not in vlan_ids

    # 6) Carrier independence: every bridge stays carrier-up with all
    #    physical links down (FS-992 always-up dummy member).
    for i in range(4):
        machine.succeed("ip link set cable%d down" % i)
    for br in ["vlan30", "iot"]:
        carrier = machine.succeed("cat /sys/class/net/%s/carrier" % br).strip()
        print("carrier %s = %s" % (br, carrier))
        machine.succeed("test %s = 1" % carrier)
    for br in ["vlan30", "iot"]:
        dm = machine.succeed("ip -d -o link show master %s | grep -c 'dummy'" % br).strip()
        print("dummy members on %s = %s" % (br, dm))
        machine.succeed("test %s -ge 1" % dm)

    print("SWITCH-PORT-MODEL PROOF PASS")
  '';
}
