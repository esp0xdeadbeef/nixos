# Hetzner cloud NIC.
#
# s-gamma's network.nix exists because TransIP hands out an extra IPv6 address
# through a SOPS env file that a unit has to apply. Hetzner does not: the
# address is on the NIC already (DHCP for IPv4, a routed /64 for IPv6), so the
# only decisions here are "use DHCP" and "what may be reached".
{ config, lib, pkgs, relativeRepo, ... }:
{
  networking.useDHCP = lib.mkDefault true;

  # Let the host resolve k3s Service DNS (used by containerd registry mirrors)
  # through CoreDNS for cluster-local names only; normal DNS stays with DHCP.
  services.resolved.enable = true;
  services.resolved.settings.Resolve = {
    DNS = [ "10.43.0.10" ];
    Domains = [ "~svc.cluster.local" "~cluster.local" ];
  };

  # Hetzner routes a /64 to this server but does not deliver it by SLAAC, so the
  # address has to be configured. It is a public address and therefore a secret
  # as far as this repository is concerned: it is read at runtime, never written
  # into the tree.
  sops.secrets.public_ipv6 = {
    sopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";
    restartUnits = [ "s-delta-ipv6.service" ];
  };

  # A delegation needs at least two nameservers that do *not* resolve to the
  # same address (IANA's authoritative-nameserver requirements, enforced by the
  # .nl registry). ns1 and ns2 both pointed at the primary address, which is
  # exactly why the registry refused the nameserver change; this second address
  # gives ns2 its own.
  sops.secrets."public_ipv6_secondary" = {
    sopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";
    restartUnits = [ "s-delta-ipv6.service" ];
  };

  systemd.services.s-delta-ipv6 = {
    description = "Configure the routed IPv6 address on the public NIC";
    wantedBy = [ "network-online.target" "nginx.service" "knot.service" ];
    after = [ "network-online.target" "sops-install-secrets.service" ];
    wants = [ "network-online.target" "sops-install-secrets.service" ];
    path = with pkgs; [ iproute2 coreutils ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = ''
      set -euo pipefail
      addr=$(cat ${config.sops.secrets.public_ipv6.path})
      ip -6 addr replace "$addr" dev enp1s0
      if [ -r ${config.sops.secrets."public_ipv6_secondary".path} ]; then
        secondary=$(cat ${config.sops.secrets."public_ipv6_secondary".path})
        ip -6 addr replace "$secondary" dev enp1s0
      fi
      ip -6 route replace default via fe80::1 dev enp1s0
    '';
  };

  # DNS-01 has to be answerable by the cluster, not by the registrar's panel:
  # Let's Encrypt queries `_acme-challenge.<domain>` at whatever NS the zone
  # delegates to, so the public :53 on this edge is forwarded into the k3s node
  # where the authoritative zone actually lives. 53 -> 5353 because the node
  # already binds 53 for its own cluster DNS.
  networking.nat = {
    enable = true;
    externalInterface = "enp1s0";
    # Declarative NAT: the router module owns the ruleset, and the mesh is an
    # internal interface so replies are handled without hand-written nft.
    internalInterfaces = [ "nebula.cluster" ];
    forwardPorts = [
      # knot on this host is authoritative on :53; nothing is forwarded to k8s.
      # Mail transports belong to the cluster too: MX already points at the
      # mail host today, but the edge must be able to carry 25/465/587/993 into
      # the node the moment a mail workload exists there, otherwise "mail in
      # the cluster" is unreachable no matter what runs in k8s.
      # IMAP without TLS while the cluster has no certificate of its own; 993
      # stays wired so switching it on is a server-side change only.
    ];
  };

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      22
      80
      443
      53
      25
      465
      587
      993
      143
    ];
    allowedUDPPorts = [ 53 ];
    # Per-client Nebula lighthouses (41000-41999/udp) and generic TCP/UDP
    # port forwarding rules (42000-49999/tcp+udp) are bound on this edge by
    # k3s ServiceLB hostPort pods. The admin-app allocates unique ports.
    allowedTCPPortRanges = [
      {
        from = 42000;
        to = 49999;
      }
    ];
    allowedUDPPortRanges = [
      {
        from = 41000;
        to = 41999;
      }
      {
        from = 42000;
        to = 49999;
      }
    ];
    filterForward = false;
    # The mesh is not a trusted zone: every upstream is a specific 100.64.0.x
    # address, so opening the port to the world buys nothing.
    checkReversePath = lib.mkForce false;

    # The DNAT target lives on the mesh, so replies from the cluster would leave
    # from s-tau and never come back to the client. Masquerading the forwarded
    # query makes the reply return through this edge, where conntrack restores
    # the original destination.
    extraCommands = ''
      # The old home Nebula mesh (100.64.0.0/16) is not part of this host anymore.
      # Reject explicitly so stray probes cannot leak via the default route and
      # so the old mesh gateway is never reachable from the public edge.
      iptables -C OUTPUT -d 100.64.0.0/16 -j REJECT --reject-with icmp-admin-prohibited 2>/dev/null ||
        iptables -I OUTPUT 1 -d 100.64.0.0/16 -j REJECT --reject-with icmp-admin-prohibited
      iptables -t nat -C POSTROUTING -o nebula.cluster -p tcp -m multiport --dports 25,465,587,993,143 -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -o nebula.cluster -p tcp -m multiport --dports 25,465,587,993,143 -j MASQUERADE
      iptables -t nat -C POSTROUTING -o nebula.cluster -p udp --dport 5353 -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -o nebula.cluster -p udp --dport 5353 -j MASQUERADE
      iptables -t nat -C POSTROUTING -o nebula.cluster -p tcp --dport 5353 -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -o nebula.cluster -p tcp --dport 5353 -j MASQUERADE
    '';
  };

  # Publishes this host's addresses for services whose listener config is
  # generated from them (knot). Computed from the interface, never a literal.
  systemd.services.s-delta-network-addresses = {
    description = "Publish this host's public addresses";
    wantedBy = [ "multi-user.target" ];
    before = [ "knot.service" ];
    path = with pkgs; [ iproute2 gawk coreutils ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = ''
      set -euo pipefail
      out=/run/s-delta-network-addresses.env
      v4=""
      v6=""
      for _ in $(seq 1 60); do
        v4=$(ip -4 -o addr show dev enp1s0 scope global | ${pkgs.gawk}/bin/awk '{print $4}' | cut -d/ -f1 | head -1)
        v6=$(ip -6 -o addr show dev enp1s0 scope global | ${pkgs.gawk}/bin/awk '{print $4}' | cut -d/ -f1 | head -1)
        [ -n "$v4" ] && [ -n "$v6" ] && break
        sleep 1
      done
      [ -n "$v4" ] || { echo "s-delta-network-addresses: no public IPv4 on enp1s0" >&2; exit 1; }
      printf 'PUBLIC_IPV4=%s\nWEB_IPV6=%s\n' "$v4" "$v6" > "$out"
    '';
  };
}
