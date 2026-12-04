# Track the nixos-26.11 release channel: s-tau is a builder host whose purpose
# is to follow current upstream, and its role does not depend on a specific
# release series -- so it follows the newest release branch rather than the
# flake's older 26.05 pin.
#
# The value names a flake input (any input exposing `lib` and `legacyPackages`);
# `stable` means the flake's release-pinned `nixpkgs` and is the default.
{ nixpkgs = "nixpkgs-26-11"; }
