{ config
, inputs
, lib
, relativeRepo
, profiles
, ...
}:
let
  labSource = "active-lab";
  vmNics = [
    {
      nicId = "nic0";
      bridge = "vmbr4";
    }
    {
      nicId = "nic1";
      bridge = "vmbr4";
    }
    {
      nicId = "nic2";
      bridge = "vmbr4";
    }
    {
      nicId = "nic3";
      bridge = "vmbr4";
    }
    {
      nicId = "nic4";
      bridge = "vmbr4";
    }
    {
      nicId = "nic5";
      bridge = "vmbr4";
    }
  ];
in
{
  _module.args.sRouterNixosLabProfile = {
    inherit labSource;
    labSelector = "s-router-nixos";
  };

  networking.hostName = lib.mkForce "s-router-nixos";

  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config-routers-without-network")
    profiles.nixos.network.router-vlan2-runtime-contract

    (import ./renderers.nix {
      inherit inputs lib relativeRepo;
      inherit labSource vmNics;

      system = "x86_64-linux";

      selectorFile = "nixos/virtual-machine/nixos-shell-vm/s-router-nixos/default.nix";
    })
  ];

  # The Nebula renderer materializes the core-node PKI profile from these
  # SOPS-backed secrets before container@nixos-router-core-nebula starts.
  sops.secrets = lib.genAttrs [
    "nebula-profile-nixos-router-core-nebula-ca-crt"
    "nebula-profile-nixos-router-core-nebula-crt"
    "nebula-profile-nixos-router-core-nebula-key"
  ]
    (_: {
      sopsFile = relativeRepo.sourcePath "secrets/s-router-nixos.yaml";
    });

  # Host-local reboot rebuilds on nixos-shell use the virtio root disk only for
  # the running system; they must not try to install GRUB onto that disk.
  boot.loader.grub.enable = lib.mkForce true;
  boot.loader.grub.efiSupport = lib.mkForce false;
  boot.loader.grub.device = lib.mkOverride 1 "nodev";
  boot.loader.grub.devices = lib.mkOverride 1 [ "nodev" ];
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.loader.efi.canTouchEfiVariables = lib.mkForce false;

}
