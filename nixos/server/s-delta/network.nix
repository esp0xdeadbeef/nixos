# Hetzner cloud NIC.
#
# s-gamma's network.nix exists because TransIP hands out an extra IPv6 address
# through a SOPS env file that a unit has to apply. Hetzner does not: the
# address is on the NIC already (DHCP for IPv4, a routed /64 for IPv6), so the
# only decisions here are "use DHCP" and "what may be reached".
{ config, lib, ... }:
{
  networking.useDHCP = lib.mkDefault true;

  networking.firewall = {
    enable = true;
    allowedTCPPorts = [
      22
      80
      443
    ];
    # The mesh is not a trusted zone: every upstream is a specific 100.64.0.x
    # address, so opening the port to the world buys nothing.
    checkReversePath = lib.mkForce false;
  };
}
