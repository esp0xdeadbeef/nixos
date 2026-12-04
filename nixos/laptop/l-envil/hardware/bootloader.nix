{ config
, pkgs
, ...
}:
{

  #############################
  # Bootloader and Kernel Options
  #############################

  # Lanzaboote (signed UKIs, replacing stock systemd-boot) is owned by
  # profiles.nixos.boot.lanzaboote: the enable/guard/canTouchEfiVariables trio and
  # the PKI bundle path are shared with l-esp, s-tau and s-sigma, so only what
  # belongs to this machine is stated here.
  #
  # configurationLimit = 15 matches the /boot this host was installed with;
  # lowering it would start pruning rollback targets that the impermanence
  # rollback notes rely on.
  local.boot.lanzaboote = {
    enable = true;
    autoGenerateKeys = true;
    configurationLimit = 15;
  };

  # allow nesting in vms:
  boot.extraModprobeConfig = "options kvm_intel nested=1";

  # Initrd settings.
  #
  # No `boot.initrd.systemd.enable` here: the scripted initrd was removed in
  # 26.11, the systemd initrd is the only implementation and setting the option
  # is a hard evaluation error. This host tracks the 26.11 release channel (see
  # ../nixpkgs.nix), so the option must not be set.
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
