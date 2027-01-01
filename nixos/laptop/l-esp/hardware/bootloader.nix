{ inputs
, config
, pkgs
, lib
, ...
}:

{

  boot.initrd.systemd.tpm2.enable = true;
  systemd.tpm2.enable = true;
  # boot.initrd.luks.devices.root = {
  #   device = "/dev/disk/by-partuuid/c5c3e4e1-f22d-429f-b3a2-50775c673279";
  # };
  # security.tpm2.enable = true;

  #   fileSystems."/" = {
  #     device = "/dev/root_vg/root";
  #     fsType = "btrfs";
  #     options = [ "subvol=root" ];
  # };

  # Lanzaboote (signed UKIs, replacing stock systemd-boot) and the systemd initrd
  # come from profiles.nixos.boot.lanzaboote; see ../default.nix for the stanza.
  # This host used to repeat `boot.loader.systemd-boot.enable = lib.mkForce
  # false` here (commented out) while hardware/lanzaboote.nix set it again live.

  # Allow modifying EFI variables
  fileSystems."/boot".options = lib.mkForce [
    "fmask=0077"
    "dmask=0077"
  ];

  # allow nesting in vms:
  # boot.extraModprobeConfig = "options kvm_intel nested=1";

}
