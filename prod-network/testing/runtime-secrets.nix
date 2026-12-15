{ config, ... }:

let
  inventoryRuntimeSecretFile = ./secrets/runtime.yaml;
in
{
  sops.secrets = {
    pppoe-username.sopsFile = inventoryRuntimeSecretFile;
    pppoe-password.sopsFile = inventoryRuntimeSecretFile;

    subnet-ipv6-vlan2 = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };

    subnet-ipv6-vlan3 = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };

    subnet-ipv6-vlan7 = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };

    subnet-ipv6-vlan8 = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };

    # The same delegated /48 parent is delivered to every wan-allowed neon
    # tenant; the renderer carves its explicit /64 slot from it (FS-030/FS-040,
    # FS-350-HDS-010-SDS-010-SMS-060).
    subnet-ipv6-neon-mgmt = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };

    subnet-ipv6-neon-svc = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };

    subnet-ipv6-neon-clients = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };

    subnet-ipv6-neon-iot = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };

    subnet-ipv6-neon-iot-srv = {
      sopsFile = inventoryRuntimeSecretFile;
      key = "subnet-ipv6";
      owner = "root";
      mode = "0400";
    };
  };
}
