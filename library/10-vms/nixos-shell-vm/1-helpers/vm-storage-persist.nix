{ lib
, config
, pkgs
, inputs
, ...
}:
let
  # nixos-shell migrated from 9p to virtiofs in 2.3.0 (upstream commit 59c2a95),
  # and that release requires `virtualisation.sharedDirectories.{writable,cache}`.
  # Those options exist on nixpkgs 26.11 and newer; the 26.05 option of the same
  # name is the older 9p-shaped one (source/target/securityModel only), so the
  # 2.3.0 module cannot evaluate against it.
  #
  # The choice therefore follows *this guest's* nixpkgs release, not the host's.
  # A guest stays on 9p until it is itself moved to 26.11 via its own
  # `<guest>/nixpkgs.nix`; moving a hypervisor to 26.11 does not change how the
  # VMs it runs share files, because each VM is an independent NixOS config.
  guestUsesVirtiofs = lib.versionAtLeast lib.trivial.release "26.11";

  # Two inputs, selected per guest, so a virtiofs guest can be trialled on one
  # hypervisor without forcing every other nixos-shell guest onto 26.11.
  nixosShellInput =
    if guestUsesVirtiofs
    then inputs.nixos-shell-virtiofs
    else inputs.nixos-shell;
in
{
  imports = [
    nixosShellInput.nixosModules.nixos-shell
  ];

  # No assertion is needed for the pin pairing: `nixosShellInput` above selects
  # the 2.2.0 module for every guest below 26.11 and the 2.3.0 module for every
  # guest at or above it, so the virtiofs-only options are never referenced by a
  # tree that lacks them. flake.nix pins both inputs.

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
