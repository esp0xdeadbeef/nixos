{ lib
, config
, inputs
, relativeRepo
, ...
}:
{
  # The virtiofs-vs-9p input choice lives in nixos-shell-select.nix so this
  # module and the guests that import the nixos-shell module directly cannot
  # drift apart. One copy of the rule, one place to fix it.
  #
  # The choice follows *this guest's* nixpkgs release, not the host's: each VM
  # is an independent NixOS config, so the tree a hypervisor runs does not
  # decide how the VMs it runs share files.
  #
  # 2.2.0 defines `boot.initrd.systemd.enable` (nixos-shell-config.nix), which
  # 26.11 removed, so selecting it above 26.11 is an evaluation error rather
  # than a degraded mode.

  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/1-helpers/nixos-shell-select.nix")
  ];

  # No assertion is needed for the pin pairing: the selector above picks the
  # 2.2.0 module for every guest below 26.11 and the 2.3.0 module for every
  # guest at or above it, so the virtiofs-only options are never referenced by
  # a tree that lacks them. flake.nix pins both inputs.

  nixos-shell.mounts = {
    mountHome = false;
    extraMounts = {
      "/persist" = "/persist/vm-persists/${config.networking.hostName}";
      # I need an option to cache those images, will try to make them persistent, without using p9 shares.
      #"/var/lib/containers" = "/persist/vm-persists/${config.networking.hostName}/var/lib/containers";
    };
  };

  fileSystems."/" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [ "mode=755" ];
  };

  virtualisation.vmVariant.system.stateVersion = lib.mkDefault config.system.stateVersion;
}
