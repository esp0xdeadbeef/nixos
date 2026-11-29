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
    ./memory.nix
    ./nvidia.nix
    ./suspend-to-disk.nix
    ./usb-serial-console.nix
  ];

  boot.kernelModules = [ "iwlwifi" ];
}
