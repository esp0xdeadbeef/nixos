{ ... }:

# Host-specific inputs to the shared policy in
# `profiles/nixos/hardware/memory.nix`. Everything about *what* the policy does
# lives there; this file only supplies the numbers that depend on this machine's
# RAM and on the fact that it both compresses anon (zram) and hibernates to a
# disk swapfile.
{
  local.hardware.memory = {
    enable = true;

    # 25% of 30 GiB rather than the previous 50%. The old device was 15.5 GiB
    # and measured at 79% occupancy; compressed anon that large is unmovable and
    # occupies exactly the zone that has to satisfy iwlwifi's order-6 TXQ
    # allocations. 25% keeps compressed anon a fraction of RAM.
    zramSwap.enable = true;
    zramSwap.memoryPercent = 25;

    # This host mounts a tmpfs /tmp, so it owns the cap. 4 GiB is ~1.6x the
    # measured resident shmem peak (2.1-2.5 GiB) and still bounds it well under
    # the previous implicit half-of-RAM.
    #
    # The profile declares the mount itself (a `size=`-capped tmpfs cannot be
    # expressed by adding an option to a mount the host already declares without
    # splitting ownership of one filesystem across two files). Consequence:
    # setting `tmpfs.enable = false` here moves /tmp back onto the rotated root
    # subvolume rather than leaving an uncapped tmpfs behind.
    tmpfs.enable = true;
    tmpfs.size = "4G";
  };

  # The swapfile itself stays host-local: its path, size and resume offset are
  # suspend-to-disk facts (`./suspend-to-disk.nix`), not memory policy.
}
