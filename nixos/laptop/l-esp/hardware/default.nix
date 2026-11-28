{ pkgs, ... }:

{
  imports = [
    ./audio.nix
    ./bluetooth.nix
    ./bootloader.nix
    ./btrfs-scrub.nix
    ./hardware-configuration.nix
    ./impermanence.nix
    ./lanzaboote.nix
    ./nvidia.nix
    ./suspend-to-disk.nix
    ./tmpfs.nix
    ./usb-serial-console.nix
  ];

  boot.kernelModules = [ "iwlwifi" ];
}
