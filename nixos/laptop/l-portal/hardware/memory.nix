{ ... }:

# Host-specific inputs to the shared policy in
# `profiles/nixos/hardware/memory.nix`.
{
  local.hardware.memory = {
    enable = true;

    # No tmpfs /tmp on this host, so there is no uncapped mount to bound and
    # nothing is created here.
    tmpfs.enable = false;

    # Same as l-envil: swap is /dev/mapper/cryptswap, so a compressed layer is a
    # separate decision with no measurement behind it yet.
    zramSwap.enable = false;
  };
}
