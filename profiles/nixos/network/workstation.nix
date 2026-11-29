# The workstation network stack: firewall, container NAT and NetworkManager CLI.
#
# This profile used to be a single import of
# `library/01-general/network/default.nix`, which listed the three modules and
# nothing else -- the configuration lived in the library and the profile was an
# indirection. The modules now live here and are imported directly.
#
# The SSID seed data (`ssids.txt`, `wifi-ssid-derive.sh`) also lives in this
# directory now. It was in the same library folder and was read by four
# unrelated places -- this profile's Wi-Fi client, the nixos-shell AP module, and
# both l-portal bootloaders -- so a directory nobody owned held the single
# source of truth for a fleet-wide secret. It is now the network profile's data;
# the readers name it by that path.
{ ... }:
{
  imports = [
    ./firewall.nix
    ./nat-lxc.nix
    ./nmcli.nix
  ];
}
