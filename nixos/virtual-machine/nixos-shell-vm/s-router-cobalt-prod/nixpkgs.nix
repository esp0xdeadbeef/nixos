# Follow nixpkgs 26.11 so this guest uses the virtiofs nixos-shell module.
#
# nixos-shell 2.3.0 replaced 9p with virtiofs and sets
# `virtualisation.sharedDirectories.{writable,cache}`, which only exist on nixpkgs
# 26.11+. nixos-shell-select.nix picks the 2.3.0 module from this guest's own
# release, so declaring 26.11 here is what moves the guest off 9p. s-test was the
# canary that proved this on s-tau.
{ nixpkgs = "nixpkgs-26-11"; }
