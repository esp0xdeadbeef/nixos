{ ... }:

# Host-specific inputs to the shared policy in
# `profiles/nixos/hardware/memory.nix`.
{
  local.hardware.memory = {
    enable = true;

    # Same cap as l-esp: this host mounts a tmpfs /tmp and an uncapped one
    # inherits half of RAM as unmovable `shmem`.
    tmpfs.enable = true;
    tmpfs.size = "4G";

    # zram deliberately stays off here. This host swaps to
    # /dev/mapper/cryptswap instead, and turning on a compressed layer just
    # because an unrelated laptop does would be a policy change with no
    # measurement behind it.
    zramSwap.enable = false;
  };
}
