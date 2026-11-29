{ config
, lib
, pkgs
, ...
}:
let
  normalUserNames = lib.attrNames (
    lib.filterAttrs (_: user: user.isNormalUser or false) config.users.users
  );
in
{
  users.groups.libvirtd.members = normalUserNames;

  virtualisation.libvirtd = {
    enable = true;

    qemu = {
      package = pkgs.qemu_kvm;
      runAsRoot = true;
      swtpm.enable = true;
    };
  };

  # The desktop side of the same feature, previously kept in this profile while
  # the daemon config lived in `library/01-general/virtualization-as-host/`.
  # Folded together so "is libvirt enabled" is answered by one file.
  programs.virt-manager.enable = true;
  virtualisation.spiceUSBRedirection.enable = true;
}
