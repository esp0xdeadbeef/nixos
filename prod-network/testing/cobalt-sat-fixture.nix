{ config, lib, pkgs, ... }:
let
  # Test-only SAT facts from the cobalt testing inventory. The network model
  # ignores this block; this fixture consumes the same tenant subnets, bridges,
  # provider endpoints, and public test addresses the rendered router uses.
  satFacts = (import ./inventory-cobalt.nix { hostName = "isp-cobalt"; }).testFixtures.cobaltSat;
  wifiFacts = satFacts.wifi;
  worldFacts = satFacts.world;
  httpsServer = pkgs.writeText "world-https-server.py" ''
    import http.server, ssl, socketserver, sys, socket, threading
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            addr = self.client_address[0]
            if addr.startswith("::ffff:"):
                addr = addr[7:]
            body = (addr + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        def log_message(self, *args): pass
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain("/var/lib/world-tls/server.crt", "/var/lib/world-tls/server.key")
    class V6Server(socketserver.ThreadingTCPServer):
        address_family = socket.AF_INET6
        allow_reuse_address = True
        def server_bind(self):
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            super().server_bind()
    s6 = V6Server(("::", 443), H)
    s6.socket = ctx.wrap_socket(s6.socket, server_side=True)
    s6.serve_forever()
  '';
in
{
  virtualisation.qemu.networkingOptions = lib.mkOverride 10 [
    "-netdev user,id=site0"
    "-device virtio-net-pci,netdev=site0,mac=52:54:00:c0:ba:01"
    "-netdev user,id=lantrunk"
    "-device virtio-net-pci,netdev=lantrunk,mac=52:54:00:c0:ba:02"
  ];
  systemd.network.netdevs.test-isp-uplink = {
    netdevConfig = { Name = "isp0"; Kind = "bridge"; };
  };
  systemd.network.networks."20-uplink" = lib.mkOverride 10 {
    matchConfig.Name = "isp0";
    linkConfig.RequiredForOnline = "no";
    address = [ "203.0.113.1/24" ];
    networkConfig = { DHCP = "no"; LinkLocalAddressing = "ipv6"; };
  };
  services.dnsmasq.settings.server = lib.mkOverride 10 [ "203.0.113.80" ];

  systemd.tmpfiles.rules = [
    "d /var/lib/world-tls 0755 root root -"
    "d /run/sat-wg 0750 root root -"
  ];

  systemd.services.sat-wg-material = {
    description = "Ephemeral test WireGuard keys and endpoint facts for the fake ISP";
    wantedBy = [ "multi-user.target" ];
    after = [ "isp-fake-secrets.service" ];
    before = [ "container@.service" ];
    requiredBy = [ "container@.service" ];
    path = [ pkgs.wireguard-tools pkgs.coreutils pkgs.bash ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      set -eu
      install -d -m 0750 /run/sat-wg /run/secrets
      for vpn in onyx opal; do
        wg genkey > /run/secrets/$vpn-private-key
        wg pubkey < /run/secrets/$vpn-private-key > /run/sat-wg/$vpn-site.pub
        wg genkey > /run/sat-wg/$vpn-world.key
        wg pubkey < /run/sat-wg/$vpn-world.key > /run/secrets/$vpn-public-key
        wg genpsk > /run/secrets/$vpn-preshared-key
        cp /run/secrets/$vpn-preshared-key /run/sat-wg/$vpn.psk
        chmod 0600 /run/secrets/$vpn-* /run/sat-wg/*
      done
      printf '%s\n' '${worldFacts.wgEndpoints.onyx}' > /run/secrets/onyx-endpoint
      printf '%s\n' '${worldFacts.wgEndpoints.opal}' > /run/secrets/opal-endpoint
      printf '%s/32, %s/128\n' '${worldFacts.wgEndpoints.onyxOverlay4}' '${worldFacts.wgEndpoints.onyxOverlay6}' > /run/secrets/onyx-address
      printf '%s/32, %s/128\n' '${worldFacts.wgEndpoints.opalOverlay4}' '${worldFacts.wgEndpoints.opalOverlay6}' > /run/secrets/opal-address
      printf '%s\n' '${worldFacts.resolver}' > /run/secrets/onyx-dns
      printf '%s\n' '${worldFacts.resolver}' > /run/secrets/opal-dns
      chmod 0640 /run/secrets/onyx-* /run/secrets/opal-*
    '';
  };

  containers.world-onyx = {
    autoStart = true;
    privateNetwork = true;
    hostBridge = worldFacts.ispBridge;
    bindMounts."/var/lib/world-tls" = {
      hostPath = "/var/lib/world-tls";
      isReadOnly = false;
    };
    bindMounts."/run/sat-wg" = {
      hostPath = "/run/sat-wg";
      isReadOnly = true;
    };
    config = { config, lib, pkgs, ... }: {
      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      networking.useDHCP = false;
      networking.useNetworkd = true;
      systemd.network.enable = true;
      networking.firewall.enable = false;
      systemd.services.systemd-networkd-wait-online.enable = lib.mkOverride 10 false;
      services.resolved.enable = false;
      networking.useHostResolvConf = false;
      networking.resolvconf.enable = false;
      systemd.network.networks."20-world" = {
        matchConfig.Name = "eth0";
        linkConfig.RequiredForOnline = "no";
        address = [ "${worldFacts.publicAddress4}/24" "${worldFacts.publicAddress6}/64" ];
        networkConfig.LinkLocalAddressing = "ipv6";
      };
      services.dnsmasq = {
        enable = true;
        settings = {
          bind-interfaces = true;
          listen-address = worldFacts.publicAddress4;
          port = 53;
          no-resolv = true;
          address = [
            "/${worldFacts.httpsName}/${worldFacts.publicAddress4}"
            "/${worldFacts.httpsName}/${worldFacts.publicAddress6}"
            "/.sat.test/${worldFacts.publicAddress4}"
            "/.sat.test/${worldFacts.publicAddress6}"
            "/.1.1.1.1.nip.io/${worldFacts.publicAddress4}"
          ];
          local = [ "/sat.invalid/" ];
          local-ttl = 60;
        };
      };
      systemd.services.world-wg = {
        description = "Fake internet WireGuard peer for onyx and return route to opal";
        after = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        path = [ pkgs.wireguard-tools pkgs.iproute2 pkgs.coreutils pkgs.bash pkgs.procps ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          set -eu
          ip link add wg-onyx type wireguard
          wg set wg-onyx listen-port 1637 private-key /run/sat-wg/onyx-world.key \
            peer "$(cat /run/sat-wg/onyx-site.pub)" preshared-key /run/sat-wg/onyx.psk \
            allowed-ips 10.2.31.0/24,10.1.1.2/32,fd42:dead:beef:231::/64,fd42:dead:feed:c1e::/64
          ip link set wg-onyx up
          ip route replace 10.1.1.2/32 dev wg-onyx
          ip -6 route replace fd42:dead:feed:c1e::/64 dev wg-onyx
          # Opal tunnel terminates in world-opal (.81); route its return traffic
          # there so both tunnels can reach the same public endpoint .80.
          ip route replace ${worldFacts.wgEndpoints.opalOverlay4}/32 via ${worldFacts.wgEndpoints.opalAddress4} dev eth0
          ip -6 route replace fd42:dead:feed:c1f::/64 via ${worldFacts.wgEndpoints.opalAddress6} dev eth0
          sysctl -w net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
        '';
      };
      systemd.services.world-https = {
        description = "Fake internet HTTPS endpoint for ifconfig.me";
        wantedBy = [ "multi-user.target" ];
        after = [ "dnsmasq.service" ];
        path = [ pkgs.openssl pkgs.python3 pkgs.coreutils pkgs.bash ];
        serviceConfig = {
          Type = "simple";
          Restart = "always";
          RestartSec = 1;
        };
        script = ''
          set -eu
          mkdir -p /var/lib/world-tls
          if [ ! -s /var/lib/world-tls/server.crt ]; then
            ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes \
              -keyout /var/lib/world-tls/ca.key -out /var/lib/world-tls/ca.crt \
              -days 2 -subj "/CN=Sat Test Root CA" \
              -addext "basicConstraints=critical,CA:TRUE" >/dev/null 2>&1
            ${pkgs.openssl}/bin/openssl req -newkey rsa:2048 -nodes \
              -keyout /var/lib/world-tls/server.key -out /var/lib/world-tls/server.csr \
              -subj "/CN=ifconfig.me" >/dev/null 2>&1
            printf 'subjectAltName=DNS:ifconfig.me\nextendedKeyUsage=serverAuth\n' \
              > /var/lib/world-tls/ext.cnf
            ${pkgs.openssl}/bin/openssl x509 -req -in /var/lib/world-tls/server.csr \
              -CA /var/lib/world-tls/ca.crt -CAkey /var/lib/world-tls/ca.key \
              -CAcreateserial -out /var/lib/world-tls/server.crt -days 2 \
              -extfile /var/lib/world-tls/ext.cnf >/dev/null 2>&1
            chmod 0644 /var/lib/world-tls/ca.crt /var/lib/world-tls/server.crt
            chmod 0600 /var/lib/world-tls/ca.key /var/lib/world-tls/server.key
          fi
          exec ${pkgs.python3}/bin/python3 ${httpsServer}
        '';
      };
      environment.systemPackages = with pkgs; [ wireguard-tools tcpdump iproute2 procps ];
      system.stateVersion = "26.05";
    };
  };

  containers.world-opal = {
    autoStart = true;
    privateNetwork = true;
    hostBridge = worldFacts.ispBridge;
    bindMounts."/run/sat-wg" = {
      hostPath = "/run/sat-wg";
      isReadOnly = true;
    };
    config = { config, lib, pkgs, ... }: {
      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
      };
      networking.useDHCP = false;
      networking.useNetworkd = true;
      systemd.network.enable = true;
      networking.firewall.enable = false;
      systemd.services.systemd-networkd-wait-online.enable = lib.mkOverride 10 false;
      services.resolved.enable = false;
      networking.useHostResolvConf = false;
      networking.resolvconf.enable = false;
      systemd.network.networks."20-world" = {
        matchConfig.Name = "eth0";
        linkConfig.RequiredForOnline = "no";
        address = [ "${worldFacts.wgEndpoints.opalAddress4}/24" "${worldFacts.wgEndpoints.opalAddress6}/64" ];
        networkConfig.LinkLocalAddressing = "ipv6";
      };
      systemd.services.world-wg = {
        description = "Fake internet WireGuard peer for opal forwarding to world-onyx";
        after = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        path = [ pkgs.wireguard-tools pkgs.iproute2 pkgs.coreutils pkgs.bash pkgs.procps ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          set -eu
          ip link add wg-opal type wireguard
          wg set wg-opal listen-port 1637 private-key /run/sat-wg/opal-world.key \
            peer "$(cat /run/sat-wg/opal-site.pub)" preshared-key /run/sat-wg/opal.psk \
            allowed-ips 10.2.31.0/24,10.1.1.13/32,fd42:dead:beef:231::/64,fd42:dead:feed:c1f::/64
          ip link set wg-opal up
          ip route replace 10.1.1.13/32 dev wg-opal
          ip -6 route replace fd42:dead:feed:c1f::/64 dev wg-opal
          sysctl -w net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
        '';
      };
      environment.systemPackages = with pkgs; [ wireguard-tools iproute2 procps ];
      system.stateVersion = "26.05";
    };
  };

  containers.tenant-tang.hostBridge = lib.mkOverride 10 wifiFacts.unlockPlaneBridge;
  containers.tenant-client.bindMounts."/run/world-tls" = {
    hostPath = "/var/lib/world-tls";
    isReadOnly = true;
  };
  containers.tenant-client-vpn = {
    autoStart = true;
    privateNetwork = true;
    hostBridge = wifiFacts.vpnClientBridge;
    bindMounts."/run/world-tls" = {
      hostPath = "/var/lib/world-tls";
      isReadOnly = true;
    };
    config = { pkgs, lib, ... }: {
      networking.firewall.enable = false;
      networking.useDHCP = false;
      networking.useNetworkd = true;
      systemd.network.enable = true;
      networking.useHostResolvConf = lib.mkOverride 10 false;
      services.resolved.enable = true;
      networking.resolvconf.enable = false;
      systemd.network.networks."20-eth0" = {
        matchConfig.Name = "eth0";
        networkConfig = {
          DHCP = "ipv4";
          IPv6AcceptRA = true;
        };
        dhcpV4Config.UseRoutes = true;
        dhcpV4Config.UseDNS = true;
      };
      environment.systemPackages = with pkgs; [ curl iputils traceroute dnsutils iproute2 wireguard-tools tcpdump ];
      system.stateVersion = "26.05";
    };
  };

  # A second tenant client on the rendered iot bridge (VLAN 50), the same
  # rendered bridge the cobalt physical mxl_lan1/mxl_lan2 access jacks bind to.
  # This proves the access-iot DHCP/gateway path carries a LAN client even with
  # no physical cable member supplying bridge carrier (FS-160/FS-992).
  containers.tenant-client-iot = {
    autoStart = true;
    privateNetwork = true;
    hostBridge = wifiFacts.iotClientBridge;
    bindMounts."/run/world-tls" = {
      hostPath = "/var/lib/world-tls";
      isReadOnly = true;
    };
    config = { pkgs, lib, ... }: {
      networking.firewall.enable = false;
      networking.useDHCP = false;
      networking.useNetworkd = true;
      systemd.network.enable = true;
      networking.useHostResolvConf = lib.mkOverride 10 false;
      services.resolved.enable = true;
      networking.resolvconf.enable = false;
      systemd.network.networks."20-eth0" = {
        matchConfig.Name = "eth0";
        networkConfig.DHCP = "ipv4";
        dhcpV4Config.UseRoutes = true;
        dhcpV4Config.UseDNS = true;
      };
      environment.systemPackages = with pkgs; [ curl iputils dnsutils iproute2 ];
      system.stateVersion = "26.05";
    };
  };

  boot.kernelModules = [ "mac80211_hwsim" ];
  boot.extraModprobeConfig = "options mac80211_hwsim radios=4";
  services.udev.extraRules = ''
    SUBSYSTEM=="net", ACTION=="add", KERNEL=="wlan0", NAME="wlp1s0"
    SUBSYSTEM=="net", ACTION=="add", KERNEL=="wlan1", NAME="wlp1s-5"
    SUBSYSTEM=="net", ACTION=="add", KERNEL=="wlan2", NAME="wlp1s-6"
    SUBSYSTEM=="net", ACTION=="add", KERNEL=="wlan3", NAME="wcli"
  '';
  systemd.services.wifi-test-secret = {
    description = "Write ephemeral fake test Wi-Fi secret";
    wantedBy = [ "multi-user.target" ];
    before = [ "ap-conf-wlp1s0.service" "ap-conf-wlp1s-5.service" "ap-conf-wlp1s-6.service" ];
    requiredBy = [ "ap-conf-wlp1s0.service" "ap-conf-wlp1s-5.service" "ap-conf-wlp1s-6.service" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    script = ''
      set -eu
      install -d -m 0750 /run/secrets
      # Ephemeral test material only: generate random fake values inside the VM
      # so no credential-like payload is committed to the repository.
      token() {
        head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'
      }
      cat > /run/secrets/cobalt-wifi <<EOF
      generations:
        SEED:
          seed: $(token)
          cobalt-clients:
            psk: $(token)
          cobalt-clients-vpn:
            psk: $(token)
          cobalt-mgmt:
            psk: $(token)
          cobalt-unlock:
            psk: $(token)
      EOF
      chmod 0640 /run/secrets/cobalt-wifi
    '';
  };
  environment.systemPackages = with pkgs; [ wpa_supplicant iw busybox iproute2 openssl python3 ndisc6 ];
}
