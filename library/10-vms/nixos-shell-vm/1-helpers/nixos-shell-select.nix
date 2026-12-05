{ lib
, inputs
, ...
}:
let
  # nixos-shell 2.3.0 (upstream 59c2a95) replaced 9p with virtiofs and sets
  # `virtualisation.sharedDirectories.{writable,cache}`, which only exist on
  # nixpkgs 26.11+. The 26.05 option of the same name is the older 9p shape
  # (source/target/securityModel), so 2.3.0 cannot evaluate against it.
  #
  # The choice follows *this guest's* nixpkgs release, not the hypervisor's:
  # each VM is an independent NixOS config, so moving a host to 26.11 does not
  # change how the VMs it runs share files.
  #
  # This module only selects the input. Guests that import it also inherit the
  # `nixos-shell` option tree, so it is safe to import anywhere the module was
  # previously imported directly.
  useVirtiofs = lib.versionAtLeast lib.trivial.release "26.11";
in
{
  imports = [
    (if useVirtiofs then inputs.nixos-shell-virtiofs else inputs.nixos-shell).nixosModules.nixos-shell
  ];
}
