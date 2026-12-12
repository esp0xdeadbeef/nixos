# Hetzner cloud NIC.
#
# s-gamma's network.nix exists because TransIP hands out an extra IPv6 address
# through a SOPS env file that a unit has to apply. Hetzner does not: the
# address is on the NIC already (DHCP for IPv4, a routed /64 for IPv6), so the
# only decisions here are "use DHCP" and "what may be reached".
{ config, lib, pkgs, ... }:
{
  networking.useDHCP = lib.mkDefault true;

  # Forwarded connections into the mesh need their replies to come back through
  # this edge; without it the peer sees the node's mesh address and drops the
  # answer. Scoped to the forwarded service ports only, so nothing else that
  # traverses this host is rewritten.
  systemd.services.mesh-masquerade = {
    description = "Masquerade forwarded mail/DNS traffic into the mesh";
    after = [ "firewall.service" ];
    wants = [ "firewall.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = ''
      nft=${lib.getExe' pkgs.nftables "nft"}
      $nft list chain ip nat nixos-nat-post | grep -q 'dport { 25, 80, 143, 443, 465, 587 }' || {
        $nft add rule ip nat nixos-nat-post oifname "nebula.mesh" tcp dport { 25, 80, 143, 443, 465, 587 } masquerade
        $nft add rule ip nat nixos-nat-post oifname "nebula.mesh" udp dport 5353 masquerade
        $nft add rule ip nat nixos-nat-post oifname "nebula.mesh" tcp dport 5353 masquerade
      }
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
    forwardPorts = [
      { sourcePort = 53; destination = "100.64.0.21:5353"; proto = "udp"; }
      { sourcePort = 53; destination = "100.64.0.21:5353"; proto = "tcp"; }
      # Mail transports belong to the cluster too: MX already points at the
      # mail host today, but the edge must be able to carry 25/465/587/993 into
      # the node the moment a mail workload exists there, otherwise "mail in
      # the cluster" is unreachable no matter what runs in k8s.
      { sourcePort = 25; destination = "100.64.0.21:25"; proto = "tcp"; }
      { sourcePort = 465; destination = "100.64.0.21:465"; proto = "tcp"; }
      { sourcePort = 587; destination = "100.64.0.21:587"; proto = "tcp"; }
      { sourcePort = 993; destination = "100.64.0.21:993"; proto = "tcp"; }
      # IMAP without TLS while the cluster has no certificate of its own; 993
      # stays wired so switching it on is a server-side change only.
      { sourcePort = 143; destination = "100.64.0.21:143"; proto = "tcp"; }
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
    filterForward = false;
    # The mesh is not a trusted zone: every upstream is a specific 100.64.0.x
    # address, so opening the port to the world buys nothing.
    checkReversePath = lib.mkForce false;

    # The DNAT target lives on the mesh, so replies from the cluster would leave
    # from s-tau and never come back to the client. Masquerading the forwarded
    # query makes the reply return through this edge, where conntrack restores
    # the original destination.
    extraCommands = ''
      iptables -t nat -C POSTROUTING -o nebula.mesh -p tcp -m multiport --dports 25,465,587,993,143 -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -o nebula.mesh -p tcp -m multiport --dports 25,465,587,993,143 -j MASQUERADE
      iptables -t nat -C POSTROUTING -o nebula.mesh -p udp --dport 5353 -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -o nebula.mesh -p udp --dport 5353 -j MASQUERADE
      iptables -t nat -C POSTROUTING -o nebula.mesh -p tcp --dport 5353 -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -o nebula.mesh -p tcp --dport 5353 -j MASQUERADE
    '';
  };
}
