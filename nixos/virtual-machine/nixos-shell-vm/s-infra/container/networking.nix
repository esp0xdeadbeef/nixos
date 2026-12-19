{ lib, ... }:

{
  networking.useNetworkd = true;

  systemd.network = {
    enable = true;

    networks."10-veth0" = {
      matchConfig.Name = "veth0";

      # The UniFi devices inform to the controller's vlan2 address. Keep it
      # static so a container restart cannot move the controller to a different
      # DHCP lease and take every adopted device offline.
      address = [ "192.168.1.114/24" ];
      gateway = [ "192.168.1.1" ];
      dns = [ "192.168.1.1" ];
      domains = [ "lan" ];

      networkConfig = {
        DHCP = "no";
        IPv6AcceptRA = "yes";
      };
    };
  };

  systemd.services.systemd-networkd-wait-online.enable = lib.mkForce false;
}
