{ inputs
, lib
, config
, name
, relativeRepo
, profiles
, ...
}:

let
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  local.ssh.authorizedKeysCleanup.enable = true;

  imports = [
    profiles.nixos.ssh.authorized-keys-cleanup
    (relativeRepo.module "library/10-vms/nixos-shell-vm/1-helpers/nixos-shell-select.nix")
    profiles.nixos.nix.flake-inputs
    profiles.nixos.nixpkgs.allow-unfree
    profiles.nixos.nixpkgs.local-overlays

    (relativeRepo.module "library/10-vms/default.nix")
    (relativeRepo.module "profiles/nixos/desktop/shell-env.nix")
    (relativeRepo.module "library/10-vms/nixos-shell-vm/1-helpers/debug-packages.nix")
  ];

  networking.hostName = name;
  networking.useDHCP = lib.mkDefault true;
  networking.firewall.allowedTCPPorts = [ 22 ];

  services.openssh.enable = true;
  users.users.root.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "l-portal" "l-esp" "s-agents" ];

  users.users.deadbeef = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = config.users.users.root.openssh.authorizedKeys.keys;
  };

  security.sudo.wheelNeedsPassword = false;

  virtualisation = {
    cores = 2;
    memorySize = 2048;
    diskSize = 8192;
    qemu.networkingOptions = lib.mkForce [
      "-nic"
      "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22"
    ];
  };

  nixos-shell.mounts = {
    mountHome = false;
    mountNixProfile = false;
  };

  system.stateVersion = "26.05";
}
