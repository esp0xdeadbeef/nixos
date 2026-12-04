# Canary for the 9p -> virtiofs nixos-shell migration.
#
# s-test is the throwaway test guest, and it is the first nixos-shell VM moved to
# nixpkgs 26.11. That release is what makes the virtiofs-only
# `virtualisation.sharedDirectories.{writable,cache}` options available, so this
# guest picks up the 2.3.0 `nixos-shell-virtiofs` input instead of the 9p 2.2.0
# one (see library/10-vms/nixos-shell-vm/1-helpers/vm-storage-persist.nix).
#
# Keep it here, and keep it the *only* guest on 26.11, until virtiofs shares are
# confirmed healthy on the hypervisor that runs it (s-tau). Only then move the
# guests that matter.
{ nixpkgs = "nixpkgs-26-11"; }
