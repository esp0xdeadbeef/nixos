{ config
, pkgs
, ...
}:
{

  #############################
  # Bootloader and Kernel Options
  #############################

  # Lanzaboote (signed UKIs, replacing stock systemd-boot) is owned by
  # profiles.nixos.boot.lanzaboote: the enable/guard/canTouchEfiVariables trio,
  # the PKI bundle path and the generation limit are shared with l-esp, s-tau and
  # s-sigma. Only what belongs to this machine is stated here.
  local.boot.lanzaboote = {
    enable = true;
    autoGenerateKeys = true;
  };

  # allow nesting in vms:
  boot.extraModprobeConfig = "options kvm_intel nested=1";

  # The systemd initrd (`boot.initrd.systemd.enable`) is owned by
  # profiles.nixos.boot.lanzaboote, which sets it only on releases that still
  # have the option -- on 26.11 the scripted initrd is gone and defining it is a
  # hard evaluation error.
  boot.initrd.systemd.tpm2.enable = true;
  systemd.tpm2.enable = true;

  # System packages for Secure Boot debugging
  environment.systemPackages = with pkgs; [
    tpm2-tss
  ];

  # Filesystem optimizations
  fileSystems."/".options = [ "noatime" ];

  # Swap settings (commented out)
  #swapDevices = [ ];
}
