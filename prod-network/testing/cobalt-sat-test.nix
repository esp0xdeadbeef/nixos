# Emulated cobalt-new HAT: real rendered router containers, fake ISP/world,
# fake ephemeral SOPS material, and an emulated Wi-Fi AP + client path.
#
# The router is rendered from the testing intent/inventory through the real
# renderer pipeline (via GAMP/HAT/egress-chain/isp/cobalt.nix). Only the ISP,
# the public test endpoints, and the ephemeral boot secrets are fixtures.
#
# Run with:
#   NIXOS_SRC=<staged nixos checkout> SITE_REPO=<network-site-esp checkout> \
#     nix build --impure --no-link -L --expr 'import ./cobalt-sat-test.nix'
let
  nixosSrc = builtins.getEnv "NIXOS_SRC";
  siteRepoEnv = builtins.getEnv "SITE_REPO";
  siteRepo =
    let value = if siteRepoEnv == "" then throw "set SITE_REPO to the network-site-esp checkout" else siteRepoEnv;
    in /. + value;
  nixosRepo = /. + nixosSrc;
  flake = builtins.getFlake ("path:" + nixosSrc);
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
  relativeRepo = import (nixosRepo + "/library/relative-repo.nix") {
    inherit (pkgs) lib;
    root = nixosRepo;
  };
  facts = (import (nixosRepo + "/prod-network/testing/inventory-cobalt.nix") { hostName = "isp-cobalt"; }).testFixtures.cobaltSat;
  public4 = facts.world.publicAddress4;
  public6 = facts.world.publicAddress6;
  resolver = facts.world.resolver;
  clientsGateway4 = facts.wifi.clientGateway4;
  vpnGateway4 = facts.wifi.vpnGateway4;
  vpnGateway6 = facts.wifi.vpnGateway6;
  vpnSubnet6 = facts.wifi.vpnSubnet6;
  # Every runner invocation supplies a fresh run id. It is included in the test
  # script (and therefore the test-driver derivation) so a cached VM-test store
  # path can never be reused: each run actually boots and exercises the rendered
  # router, then proves its log belongs to this invocation.
  runId =
    let value = builtins.getEnv "COBALT_SAT_RUN_ID";
    in if value == "" then "manual" else value;
  bridgeCarrierProbe = pkgs.writeText "hat-bridge-carrier.py" (
    builtins.readFile (siteRepo + "/scripts/hat-bridge-carrier.py")
  );
in
pkgs.testers.nixosTest {
  name = "cobalt-hat";
  nodes.machine = { config, lib, pkgs, ... }: {
    imports = [
      (siteRepo + "/GAMP/HAT/egress-chain/isp/cobalt.nix")
      (nixosRepo + "/prod-network/testing/cobalt-sat-fixture.nix")
      ({ config, lib, pkgs, ... }:
        import (nixosRepo + "/nixos/server/s-nodus/wifi-ap.nix") {
          inherit config lib pkgs;
          inputs = flake.inputs;
          inherit relativeRepo;
        })
    ];
    options.sops.secrets = lib.mkOption { type = lib.types.attrsOf lib.types.anything; default = { }; };
    options.nixos-shell.mounts = {
      mountHome = lib.mkOption { type = lib.types.bool; default = true; };
      mountNixProfile = lib.mkOption { type = lib.types.bool; default = true; };
    };
    config = {
      virtualisation.memorySize = lib.mkOverride 10 4096;
      virtualisation.cores = lib.mkOverride 10 4;
      virtualisation.diskSize = lib.mkOverride 10 4096;
    };
  };
  testScript = ''
    RUN_ID = ${builtins.toJSON runId}
    PUBLIC4 = "${public4}"
    PUBLIC6 = "${public6}"
    RESOLVER = "${resolver}"
    CLIENTS_GW4 = "${clientsGateway4}"
    VPN_GW4 = "${vpnGateway4}"
    VPN_GW6 = "${vpnGateway6}"
    VPN_SUBNET6 = "${vpnSubnet6}"
    BRIDGE_CARRIER_PROBE = "${bridgeCarrierProbe}"

    def run(label, cmd, limit=40):
        rc, out = machine.execute("timeout " + str(limit) + " " + cmd + " 2>&1")
        print("CMD " + label + " rc=" + str(rc) + "\n" + out)
        return rc, out

    def fail_diag(label):
        print("DIAG START " + label)
        run("diag tenant-client", "nixos-container run tenant-client -- sh -c 'readlink -f /etc/resolv.conf; resolvectl status 2>&1 || true; ip -4 route; ip -4 addr; ip -6 route'", 15)
        run("diag tenant-client-vpn", "nixos-container run tenant-client-vpn -- sh -c 'readlink -f /etc/resolv.conf; resolvectl status 2>&1 || true; ip -4 route; ip -6 route; ip -4 addr; ip -6 addr; ip route get " + PUBLIC4 + " 2>&1 || true; ip -6 route get " + PUBLIC6 + " 2>&1 || true'", 15)
        for ct in ["access-clients", "access-clients-vpn", "access-iot", "downstream-selector", "policy", "upstream-selector", "core", "core-vpn-onyx", "core-vpn-opal"]:
            cmd = "nixos-container run " + ct + " -- sh -c 'systemctl is-active unbound 2>&1 || true; systemctl --failed --no-pager --no-legend 2>&1 || true; ip -br a 2>&1 || true; ip route get " + PUBLIC4 + " 2>&1 || true; ip route show table all | head -60; ip rule; journalctl -u unbound --no-pager -n 10 2>&1 || true'"
            run("diag " + ct, cmd, 20)
        for ct in ["upstream-selector", "core-vpn-onyx", "core-vpn-opal"]:
            run("diag " + ct + " bfd", "nixos-container run " + ct + " -- sh -c 'vtysh -c \"show bfd peers brief\" 2>&1 || true; vtysh -c \"show running-config\" 2>&1 | head -80 || true; systemctl show frr -p ActiveState -p SubState -p Result 2>&1 || true; journalctl -u frr --no-pager -n 40 2>&1 || true'", 20)
        for vpn in ["onyx", "opal"]:
            run("diag core-vpn-" + vpn, "nixos-container run core-vpn-" + vpn + " -- sh -c 'ip -br a; ip route show table all | head -80; ip rule; wg show 2>&1 || true'", 20)
        print("DIAG END " + label)

    def check(label, cmd, expect=(), forbid=(), limit=40):
        rc, out = run(label, cmd, limit)
        if rc == 124:
            fail_diag(label)
            raise RuntimeError("HAT FAIL timeout " + label)
        if rc != 0:
            fail_diag(label)
            raise RuntimeError("HAT FAIL nonzero rc " + str(rc) + " " + label)
        for token in expect:
            if token not in out:
                fail_diag(label)
                raise RuntimeError("HAT FAIL missing '" + token + "' in " + label)
        for token in forbid:
            if token in out:
                fail_diag(label)
                raise RuntimeError("HAT FAIL unexpected '" + token + "' in " + label)
        print("PASS " + label)
        return out

    def check_nxdomain(label, cmd, limit=12):
        rc, out = run(label, cmd, limit)
        if rc == 124:
            raise RuntimeError("HAT FAIL negative control hung (124): " + label)
        if rc != 0:
            raise RuntimeError("HAT FAIL negative control errored rc " + str(rc) + ": " + label)
        if "status: NXDOMAIN" not in out:
            raise RuntimeError("HAT FAIL negative control did not return NXDOMAIN: " + label)
        print("PASS negative " + label)
        return out

    def check_denied(label, cmd, limit=12):
        rc, out = run(label, cmd, limit)
        if rc == 124:
            raise RuntimeError("HAT FAIL negative control hung (124): " + label)
        if rc == 0:
            raise RuntimeError("HAT FAIL negative control unexpectedly succeeded: " + label)
        if "100% packet loss" not in out and "0 received" not in out:
            raise RuntimeError("HAT FAIL negative control did not show failed reachability: " + label)
        print("PASS negative " + label)
        return out

    def wait_for(label, cmd, timeout=150):
        try:
            machine.wait_until_succeeds(cmd, timeout=timeout)
        except Exception:
            fail_diag(label)
            raise RuntimeError("HAT FAIL wait timeout: " + label)
        print("PASS wait " + label)

    print("HAT RUN_ID " + RUN_ID)
    start_all()
    wait_for("boot multi-user", "systemctl is-active multi-user.target", 360)
    wait_for("world container", "systemctl is-active container@world-onyx.service", 120)
    wait_for("world tls", "test -s /var/lib/world-tls/server.crt", 120)
    wait_for("world dnsmasq", "nixos-container run world-onyx -- systemctl is-active dnsmasq", 90)
    wait_for("world https", "nixos-container run world-onyx -- systemctl is-active world-https", 90)
    wait_for("world opal container", "systemctl is-active container@world-opal.service", 120)
    # Wait for the rendered resolver chain and the tenant DHCP-provided DNS
    # configuration before asserting resolution.  Booting the containers makes
    # container@ active before each inner unbound/health unit has converged;
    # querying earlier races systemd-resolved/DHCP and looks like "no internet".
    for ct in ["access-clients", "access-clients-vpn", "downstream-selector", "policy", "upstream-selector", "core", "core-vpn-onyx", "core-vpn-opal"]:
        wait_for(ct + " unbound", "nixos-container run " + ct + " -- systemctl is-active unbound", 180)
    wait_for("tenant wired ipv4", "nixos-container run tenant-client -- sh -c 'ip -4 addr show dev eth0 | grep -q 10.2.30.'", 150)
    wait_for("tenant wired default route", "nixos-container run tenant-client -- sh -c 'ip -4 route show default | grep -q \"via " + CLIENTS_GW4 + "\"'", 150)
    wait_for("tenant wired dhcp dns", "nixos-container run tenant-client -- sh -c 'resolvectl dns 2>/dev/null | grep -q " + CLIENTS_GW4 + "'", 120)
    wait_for("tenant vpn ipv4", "nixos-container run tenant-client-vpn -- sh -c 'ip -4 addr show dev eth0 | grep -q 10.2.31.'", 150)
    wait_for("tenant vpn default route", "nixos-container run tenant-client-vpn -- sh -c 'ip -4 route show default | grep -q \"via " + VPN_GW4 + "\"'", 150)
    wait_for("tenant vpn ipv6", "nixos-container run tenant-client-vpn -- sh -c 'ip -6 addr show dev eth0 | grep -q fd42:dead:beef:231'", 150)
    wait_for("tenant vpn ipv6 default route", "nixos-container run tenant-client-vpn -- sh -c 'ip -6 route show default | grep -q default'", 150)
    wait_for("tenant vpn dhcp dns", "nixos-container run tenant-client-vpn -- sh -c 'resolvectl dns 2>/dev/null | grep -q " + VPN_GW4 + "'", 120)
    for vpn, fabric_ip, overlay_if in [("onyx", "10.1.0.20", "overlay-onyx"), ("opal", "10.1.0.22", "overlay-opal")]:
        wait_for("core-vpn-" + vpn + " fabric address", "nixos-container run core-vpn-" + vpn + " -- sh -c 'ip -br a show upst-sele | grep -q " + fabric_ip + "'", 150)
        wait_for("core-vpn-" + vpn + " overlay", "nixos-container run core-vpn-" + vpn + " -- sh -c 'ip link show " + overlay_if + " | grep -q LOWER_UP'", 150)
        wait_for("core-vpn-" + vpn + " handshake", "nixos-container run core-vpn-" + vpn + " -- sh -c 'wg show " + overlay_if + " latest-handshakes | awk \"{print \\$2}\" | grep -qv \"^0$\"'", 150)
        wait_for("core-vpn-" + vpn + " world ping", "nixos-container run core-vpn-" + vpn + " -- timeout 5 ping -c1 -W2 " + RESOLVER, 120)

    # --- wired ordinary tenant: DNS, HTTPS 200, multi-hop IPv4 forwarding ---
    # Bounded readiness: route/control-plane convergence can finish after the
    # container units report active.  Poll the rendered path, then assert the
    # exact result below; a path that never converges fails the wait loudly.
    wait_for("wired internet ready", "nixos-container run tenant-client -- timeout 8 ping -c1 -W2 " + PUBLIC4, 180)
    wait_for("wired dns ready", "nixos-container run tenant-client -- timeout 10 getent ahostsv4 ifconfig.me", 180)
    out = check("wired ping4", "nixos-container run tenant-client -- timeout 8 ping -c2 -W2 " + PUBLIC4,
      expect=("0% packet loss", "2 received"))
    check("wired dns4", "nixos-container run tenant-client -- timeout 10 getent ahostsv4 ifconfig.me",
      expect=(PUBLIC4,), limit=15)
    check("wired https4", "nixos-container run tenant-client -- timeout 15 curl -4 -sS --cacert /run/world-tls/ca.crt -w '%{http_code} %{remote_ip}' --max-time 12 https://ifconfig.me/",
      expect=("200 " + PUBLIC4,), limit=20)
    trace4 = check("wired traceroute4", "nixos-container run tenant-client -- timeout 20 traceroute -n -w 2 -q 1 -m 10 " + PUBLIC4,
      expect=(CLIENTS_GW4, PUBLIC4), limit=25)
    if len([line for line in trace4.splitlines() if line.strip() and line.strip()[0].isdigit()]) < 4:
        raise RuntimeError("HAT FAIL wired traceroute did not cross multiple hops")
    check_nxdomain("wired dns nxdomain", "nixos-container run tenant-client -- timeout 8 dig +time=3 +tries=1 @" + CLIENTS_GW4 + " nonexistent.sat.invalid A")
    check_denied("wired denied destination", "nixos-container run tenant-client -- timeout 6 ping -c1 -W1 10.2.10.1", limit=12)
    # Ordinary tenants have no modeled IPv6 WAN uplink in the cobalt intent.
    # Their modeled IPv6 egress is proven from the VPN tenant/Wi-Fi below.
    check("wired ordinary has no modeled ipv6 default", "nixos-container run tenant-client -- sh -c '! ip -6 route show default | grep -q default'")

    # --- wired VLAN 50/iot tenant client on the rendered iot bridge ---
    # This is the rendered path the cobalt mxl_lan2 access jack binds to
    # (FS-160/FS-992): bridge carrier and DHCP/internet must not depend on a
    # physical cable member.
    wait_for("iot client ipv4", "nixos-container run tenant-client-iot -- sh -c 'ip -4 addr show dev eth0 | grep -q 10.2.50.'", 150)
    wait_for("iot client default route", "nixos-container run tenant-client-iot -- sh -c 'ip -4 route show default | grep -q default'", 150)
    wait_for("iot client dhcp dns", "nixos-container run tenant-client-iot -- sh -c 'resolvectl dns 2>/dev/null | grep -q 10.2.50.'", 120)
    wait_for("iot internet ready", "nixos-container run tenant-client-iot -- timeout 8 ping -c1 -W2 " + PUBLIC4, 180)
    wait_for("iot dns ready", "nixos-container run tenant-client-iot -- timeout 10 getent ahostsv4 ifconfig.me", 180)
    check("iot ping4", "nixos-container run tenant-client-iot -- timeout 8 ping -c2 -W2 " + PUBLIC4,
      expect=("0% packet loss", "2 received"))
    check("iot dns4", "nixos-container run tenant-client-iot -- timeout 10 getent ahostsv4 ifconfig.me",
      expect=(PUBLIC4,), limit=15)
    check("iot https4", "nixos-container run tenant-client-iot -- timeout 15 curl -4 -sS --cacert /run/world-tls/ca.crt -w '%{http_code} %{remote_ip}' --max-time 12 https://ifconfig.me/",
      expect=("200 " + PUBLIC4,), limit=20)

    # --- wired modeled-VPN tenant: IPv4 + IPv6 via rendered WireGuard/NAT ---
    # BFD-gated ECMP must have loaded both members into every selector ingress
    # table (1007/1008) before probing the VPN path; a missing BFD config leaves
    # the tables without a default and blackholes every clients-vpn flow.
    wait_for("vpn bfd ecmp ready", "nixos-container run upstream-selector -- sh -c 'vtysh -c \"show bfd peers brief\" 2>&1 | grep -q 10.1.0.20 && vtysh -c \"show bfd peers brief\" 2>&1 | grep -q 10.1.0.22 && ip route show table 1007 | grep -q \"^default\" && ip route show table 1007 | grep -q \"via 10.1.0.20\" && ip route show table 1007 | grep -q \"via 10.1.0.22\" && ip route show table 1008 | grep -q \"^default\" && ip route show table 1008 | grep -q \"via 10.1.0.20\" && ip route show table 1008 | grep -q \"via 10.1.0.22\"'", 180)
    wait_for("vpn internet4 ready", "nixos-container run tenant-client-vpn -- timeout 8 ping -c1 -W2 " + PUBLIC4, 240)
    wait_for("vpn internet6 ready", "nixos-container run tenant-client-vpn -- timeout 8 ping -6 -c1 -W2 " + PUBLIC6, 240)
    wait_for("vpn dns4 ready", "nixos-container run tenant-client-vpn -- timeout 10 getent ahostsv4 ifconfig.me", 180)
    wait_for("vpn dns6 ready", "nixos-container run tenant-client-vpn -- timeout 10 getent ahostsv6 ifconfig.me", 180)
    check("vpn ping4", "nixos-container run tenant-client-vpn -- timeout 8 ping -c2 -W2 " + PUBLIC4,
      expect=("0% packet loss", "2 received"))
    check("vpn ping6", "nixos-container run tenant-client-vpn -- timeout 8 ping -6 -c2 -W2 " + PUBLIC6,
      expect=("0% packet loss", "2 received"))
    check("vpn dns4", "nixos-container run tenant-client-vpn -- timeout 10 dig +time=4 +tries=1 @" + VPN_GW4 + " ifconfig.me A",
      expect=(PUBLIC4,), limit=15)
    check("vpn dns6", "nixos-container run tenant-client-vpn -- timeout 10 dig +time=4 +tries=1 @" + VPN_GW4 + " ifconfig.me AAAA",
      expect=(PUBLIC6,), limit=15)
    check("vpn getent4", "nixos-container run tenant-client-vpn -- timeout 10 getent ahostsv4 ifconfig.me",
      expect=(PUBLIC4,), limit=15)
    check("vpn getent6", "nixos-container run tenant-client-vpn -- timeout 10 getent ahostsv6 ifconfig.me",
      expect=(PUBLIC6,), limit=15)
    check("vpn https4", "nixos-container run tenant-client-vpn -- timeout 15 curl -4 -sS --cacert /run/world-tls/ca.crt -w '%{http_code} %{remote_ip}' --max-time 12 https://ifconfig.me/",
      expect=("200 " + PUBLIC4,), limit=20)
    check("vpn https6", "nixos-container run tenant-client-vpn -- timeout 15 curl -6 -sS --cacert /run/world-tls/ca.crt -w '%{http_code} %{remote_ip}' --max-time 12 https://ifconfig.me/",
      expect=("200 " + PUBLIC6,), limit=20)
    trace_vpn4 = check("vpn traceroute4", "nixos-container run tenant-client-vpn -- timeout 20 traceroute -n -w 2 -q 1 -m 10 " + PUBLIC4,
      expect=(VPN_GW4, PUBLIC4), limit=25)
    trace_vpn6 = check("vpn traceroute6", "nixos-container run tenant-client-vpn -- timeout 20 traceroute -6 -n -w 2 -q 1 -m 10 " + PUBLIC6,
      expect=(VPN_GW6, PUBLIC6), limit=25)
    for label, trace in [("vpn4", trace_vpn4), ("vpn6", trace_vpn6)]:
        if len([line for line in trace.splitlines() if line.strip() and line.strip()[0].isdigit()]) < 4:
            raise RuntimeError("HAT FAIL " + label + " traceroute did not cross multiple hops")
    check_nxdomain("vpn dns nxdomain", "nixos-container run tenant-client-vpn -- timeout 8 dig +time=3 +tries=1 @" + VPN_GW4 + " nonexistent.sat.invalid A")

    # --- Wi-Fi AP + client, ordinary clients SSID ---
    wait_for("ap wlp1s0 config", "test -s /run/ap/wlp1s0.conf", 150)
    wait_for("ap wlp1s0-1 config", "test -s /run/ap/wlp1s0-1.conf", 150)
    wait_for("ap wlp1s0 active", "systemctl is-active ap-wlp1s0", 150)
    wait_for("ap wlp1s0-1 active", "systemctl is-active ap-wlp1s0-1", 150)
    machine.succeed("""
      set -eu
      ip netns del wclient 2>/dev/null || true
      ip netns add wclient
      iw phy phy3 set netns name wclient
      ip netns exec wclient ip link set lo up
      ip netns exec wclient ip link set wcli up
      ip netns exec wclient sysctl -w net.ipv6.conf.wcli.accept_ra=1 net.ipv6.conf.wcli.autoconf=1 >/dev/null 2>&1 || true
      ssid=$(sed -n 's/^ssid=//p' /run/ap/wlp1s0.conf)
      psk=$(sed -n 's/^wpa_passphrase=//p' /run/ap/wlp1s0.conf)
      mkdir -p /run/wifi-ctrl /run/wpa_supplicant
      printf 'ctrl_interface=/run/wifi-ctrl\nnetwork={\nssid="%s"\nkey_mgmt=SAE\nieee80211w=2\npsk="%s"\n}\n' "$ssid" "$psk" > /run/wifi-client.conf
      ip netns exec wclient wpa_supplicant -B -Dnl80211 -iwcli -c/run/wifi-client.conf -P/run/wifi-wpa.pid -f /run/wifi-wpa.log
    """)
    wait_for("wifi clients associated", "ip netns exec wclient iw dev wcli link | grep -q Connected", 90)
    machine.succeed("""
      set -eu
      printf '%s\n' '#!/bin/sh' 'case "$1" in' 'bound|renew)' 'ip -4 addr flush dev "$interface"' 'ip -4 addr add "$ip/$mask" dev "$interface"' 'ip link set "$interface" up' 'ip -4 route replace default via "$router" dev "$interface"' 'printf "nameserver %s\n" $dns > /run/wifi-resolv.conf' 'echo "LEASE:$ip:$router:$dns" > /run/wifi-lease' ';;' 'esac' > /run/wifi-udhcpc.sh
      chmod +x /run/wifi-udhcpc.sh
      ip netns exec wclient busybox udhcpc -i wcli -s /run/wifi-udhcpc.sh -b -t 10 -T 2 -A 3
    """)
    wait_for("wifi clients lease", "test -s /run/wifi-lease", 60)
    lease = machine.succeed("cat /run/wifi-lease")
    print("WIFI_LEASE " + lease)
    lease_parts = lease.strip().split(":")
    if len(lease_parts) != 4 or lease_parts[0] != "LEASE" or not lease_parts[1].startswith("10.2.30.") or lease_parts[2] != CLIENTS_GW4 or lease_parts[3] != CLIENTS_GW4:
        raise RuntimeError("HAT FAIL wifi lease did not come from rendered clients gateway/DNS: " + lease)
    wait_for("wifi clients internet ready", "ip netns exec wclient timeout 8 ping -c1 -W2 " + PUBLIC4, 180)
    wait_for("wifi clients dns ready", "ip netns exec wclient timeout 10 dig +time=4 +tries=1 @" + CLIENTS_GW4 + " ifconfig.me A | grep -q " + PUBLIC4, 120)
    check("wifi ping4", "ip netns exec wclient timeout 8 ping -c2 -W2 " + PUBLIC4,
      expect=("0% packet loss", "2 received"))
    check("wifi dns4", "ip netns exec wclient sh -c 'cp /run/wifi-resolv.conf /etc/resolv.conf; timeout 10 dig +time=4 +tries=1 @" + CLIENTS_GW4 + " ifconfig.me A'",
      expect=(PUBLIC4,), limit=15)
    check("wifi https4", "ip netns exec wclient timeout 15 curl -4 -sS --cacert /var/lib/world-tls/ca.crt -w '%{http_code} %{remote_ip}' --max-time 12 https://ifconfig.me/",
      expect=("200 " + PUBLIC4,), limit=20)
    trace_wifi = check("wifi traceroute4", "ip netns exec wclient timeout 20 traceroute -n -w 2 -q 1 -m 10 " + PUBLIC4,
      expect=(CLIENTS_GW4, PUBLIC4), limit=25)
    if len([line for line in trace_wifi.splitlines() if line.strip() and line.strip()[0].isdigit()]) < 4:
        raise RuntimeError("HAT FAIL wifi traceroute did not cross multiple hops")
    check_nxdomain("wifi dns nxdomain", "ip netns exec wclient timeout 8 dig +time=3 +tries=1 @" + CLIENTS_GW4 + " nonexistent.sat.invalid A")
    check_denied("wifi denied destination", "ip netns exec wclient timeout 6 ping -c1 -W1 10.2.10.1")

    # --- Wi-Fi AP + client, modeled VPN clients SSID (IPv4 + IPv6 egress) ---
    machine.succeed("""
      set -eu
      kill "$(cat /run/wifi-wpa.pid)" 2>/dev/null || true
      sleep 2
      ip netns exec wclient ip addr flush dev wcli
      ip netns exec wclient ip route flush table main 2>/dev/null || true
      ssid=$(sed -n 's/^ssid=//p' /run/ap/wlp1s0-1.conf)
      psk=$(sed -n 's/^wpa_passphrase=//p' /run/ap/wlp1s0-1.conf)
      printf 'ctrl_interface=/run/wifi-ctrl\nnetwork={\nssid="%s"\nkey_mgmt=SAE\nieee80211w=2\npsk="%s"\n}\n' "$ssid" "$psk" > /run/wifi-vpn-client.conf
      rm -f /run/wifi-vpn-wpa.pid /run/wifi-vpn-lease /run/wifi-vpn-resolv.conf
      ip netns exec wclient wpa_supplicant -B -Dnl80211 -iwcli -c/run/wifi-vpn-client.conf -P/run/wifi-vpn-wpa.pid -f /run/wifi-vpn-wpa.log
    """)
    wait_for("wifi vpn associated", "ip netns exec wclient iw dev wcli link | grep -q Connected", 90)
    machine.execute("ip netns exec wclient timeout 6 rdisc6 -1 wcli >/run/wifi-vpn-ra.txt 2>&1 || true")
    wait_for("wifi vpn ipv6 address", "ip netns exec wclient ip -6 addr show dev wcli | grep -q " + VPN_SUBNET6.split("::")[0], 60)
    machine.succeed("""
      set -eu
      printf '%s\n' '#!/bin/sh' 'case "$1" in' 'bound|renew)' 'ip -4 addr flush dev "$interface"' 'ip -4 addr add "$ip/$mask" dev "$interface"' 'ip link set "$interface" up' 'ip -4 route replace default via "$router" dev "$interface"' 'printf "nameserver %s\n" $dns > /run/wifi-vpn-resolv.conf' 'echo "LEASE:$ip:$router:$dns" > /run/wifi-vpn-lease' ';;' 'esac' > /run/wifi-vpn-udhcpc.sh
      chmod +x /run/wifi-vpn-udhcpc.sh
      ip netns exec wclient busybox udhcpc -i wcli -s /run/wifi-vpn-udhcpc.sh -b -t 10 -T 2 -A 3
    """)
    wait_for("wifi vpn lease", "test -s /run/wifi-vpn-lease", 60)
    vpn_lease = machine.succeed("cat /run/wifi-vpn-lease")
    print("WIFI_VPN_LEASE " + vpn_lease)
    lease_parts = vpn_lease.strip().split(":")
    if len(lease_parts) != 4 or lease_parts[0] != "LEASE" or not lease_parts[1].startswith("10.2.31.") or lease_parts[2] != VPN_GW4 or lease_parts[3] != VPN_GW4:
        raise RuntimeError("HAT FAIL wifi vpn lease did not come from rendered vpn gateway/DNS: " + vpn_lease)
    wait_for("wifi vpn internet4 ready", "ip netns exec wclient timeout 8 ping -c1 -W2 " + PUBLIC4, 240)
    wait_for("wifi vpn internet6 ready", "ip netns exec wclient timeout 8 ping -6 -c1 -W2 " + PUBLIC6, 240)
    wait_for("wifi vpn dns4 ready", "ip netns exec wclient timeout 10 dig +time=4 +tries=1 @" + VPN_GW4 + " ifconfig.me A | grep -q " + PUBLIC4, 180)
    wait_for("wifi vpn dns6 ready", "ip netns exec wclient timeout 10 dig +time=4 +tries=1 @" + VPN_GW4 + " ifconfig.me AAAA | grep -q " + PUBLIC6, 180)
    check("wifi vpn ping4", "ip netns exec wclient timeout 8 ping -c2 -W2 " + PUBLIC4,
      expect=("0% packet loss", "2 received"))
    check("wifi vpn ping6", "ip netns exec wclient timeout 8 ping -6 -c2 -W2 " + PUBLIC6,
      expect=("0% packet loss", "2 received"))
    check("wifi vpn dns4", "ip netns exec wclient timeout 10 dig +time=4 +tries=1 @" + VPN_GW4 + " ifconfig.me A",
      expect=(PUBLIC4,), limit=15)
    check("wifi vpn dns6", "ip netns exec wclient timeout 10 dig +time=4 +tries=1 @" + VPN_GW4 + " ifconfig.me AAAA",
      expect=(PUBLIC6,), limit=15)
    check("wifi vpn getent4", "ip netns exec wclient sh -c 'cp /run/wifi-vpn-resolv.conf /etc/resolv.conf; timeout 10 getent ahostsv4 ifconfig.me'",
      expect=(PUBLIC4,), limit=15)
    check("wifi vpn getent6", "ip netns exec wclient sh -c 'cp /run/wifi-vpn-resolv.conf /etc/resolv.conf; timeout 10 getent ahostsv6 ifconfig.me'",
      expect=(PUBLIC6,), limit=15)
    check("wifi vpn https4", "ip netns exec wclient timeout 15 curl -4 -sS --cacert /var/lib/world-tls/ca.crt -w '%{http_code} %{remote_ip}' --max-time 12 https://ifconfig.me/",
      expect=("200 " + PUBLIC4,), limit=20)
    check("wifi vpn https6", "ip netns exec wclient timeout 15 curl -6 -sS --cacert /var/lib/world-tls/ca.crt -w '%{http_code} %{remote_ip}' --max-time 12 https://ifconfig.me/",
      expect=("200 " + PUBLIC6,), limit=20)
    trace_wifi_vpn4 = check("wifi vpn traceroute4", "ip netns exec wclient timeout 20 traceroute -n -w 2 -q 1 -m 10 " + PUBLIC4,
      expect=(VPN_GW4, PUBLIC4), limit=25)
    trace_wifi_vpn6 = check("wifi vpn traceroute6", "ip netns exec wclient timeout 20 traceroute -6 -n -w 2 -q 1 -m 10 " + PUBLIC6,
      expect=(VPN_GW6, PUBLIC6), limit=25)
    for label, trace in [("wifi-vpn4", trace_wifi_vpn4), ("wifi-vpn6", trace_wifi_vpn6)]:
        if len([line for line in trace.splitlines() if line.strip() and line.strip()[0].isdigit()]) < 4:
            raise RuntimeError("HAT FAIL " + label + " traceroute did not cross multiple hops")
    check_nxdomain("wifi vpn dns nxdomain", "ip netns exec wclient timeout 8 dig +time=3 +tries=1 @" + VPN_GW4 + " nonexistent.sat.invalid A")

    # Site FS-160 / platform FS-992: with every physical site port DOWN,
    # every rendered host bridge and bridge-backed VLAN child stays carrier-up
    # with its unique always-up dummy member (including br-lan-trunk/vlan30/iot).
    bridge_out = check("bridge carrier independence (physical ports down)", "python3 " + BRIDGE_CARRIER_PROBE, expect=("BRIDGE_CARRIER PASS",), limit=90)
    if "dummy=" not in bridge_out or "carrier=1" not in bridge_out:
        raise RuntimeError("HAT FAIL bridge-carrier report lacks dummy/carrier evidence")
    print("HAT PASS: wired ordinary IPv4, wired VLAN50/iot IPv4, wired modeled-VPN IPv4+IPv6, Wi-Fi ordinary IPv4, Wi-Fi modeled-VPN IPv4+IPv6, bridge/VLAN carrier independence with physical ports down; negative controls passed")
  '';
}
