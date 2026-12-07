# Banana Pi BPI-R4 Pro 4E (MediaTek MT7988A) -- the same board as s-nodus.
#
# The configuration is already aarch64 through `nixpkgs.hostPlatform` in
# ./default.nix; this file states the same fact to the FLAKE, which reads
# `<host>/system.nix` to learn a host's architecture (`hostSystemFor` in
# flake.nix). Two things depend on that answer:
#
#   * the `-cross-x86_64` build variant -- an aarch64 host that does not
#     declare its system gets no cross evaluation, so its media could only be
#     built by asking an aarch64 builder to emulate it.
#   * `vmSystem`, the guest architecture handed to nixos-shell VM modules. This
#     host does not currently read it, but the x86_64 default is exactly what
#     made s-router-cobalt-prod build an x86_64 runner around an aarch64 guest
#     (see nixos/virtual-machine/nixos-shell-vm/s-router-cobalt-prod/system.nix).
{ system = "aarch64-linux"; }
