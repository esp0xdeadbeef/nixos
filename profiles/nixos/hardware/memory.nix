# Shared memory-reclaim policy: zram, swap swappiness, tmpfs caps, the `vm.*`
# sysctls, and a bounded journal.
#
# Why this is one profile instead of per-host lines. Before this existed the
# repo set no `vm.*` value at all, and each host picked its own zram size with
# no written rationale (l-esp 50%, s-nodus 100%, l-envil/l-portal compiled the
# defaults without enabling the device). That is not a style problem: on l-esp
# it cost wifi. Measured across one 7.5-day boot:
#
#   * 313 `page allocation failure` and 458 `Tx queue alloc failed`, every one
#     of the 35 recorded failures order-6 (256 KiB) inside
#     `iwl_pcie_txq_alloc`. When `iwl_mvm` cannot get its TXQ the station
#     stream is never set up and the connection tears down -- which reads as
#     "the wifi is flapping" and is not a driver or hardware fault.
#   * `MemAvailable` was 13-16 GiB and PSI memory `full avg300` was 0.01, so it
#     was not exhaustion. `Node 0 Normal` held ~1.0 GiB free with **zero buddy
#     blocks above order-3**: it was fragmentation.
#   * The blocker was reclaimable slab (4.3 GiB of dentry/inode at
#     `vfs_cache_pressure = 100`), with 13.1 GiB of compressed anon pinned in
#     zsmalloc and 2.5 GiB of tmpfs `shmem` in `/tmp`, both unmovable.
#
# So the policy below is not tuning for its own sake. Each setting targets one
# term of that measurement; the comment on the option says which.
#
# This profile owns the *policy*. Hosts still own the numbers that depend on
# their hardware: a 30 GiB laptop and a 3.8 GiB board that hands 2 GiB to a
# fixed guest cannot share one zram percentage, and pretending otherwise is
# how s-nodus ended up with a 3.8 GiB device and no `mem_limit` to bound it.
{ config
, lib
, ...
}:
let
  cfg = config.local.hardware.memory;
in
{
  options.local.hardware.memory = {
    enable = lib.mkEnableOption "the shared memory-reclaim policy";

    zramSwap = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Enable compressed in-memory swap. This is a swap *layer*, not extra
          RAM: the compressed pages stay resident, so a too-large device turns
          anon memory into an unmovable block inside the zone that also has to
          satisfy high-order allocations.
        '';
      };

      memoryPercent = lib.mkOption {
        type = lib.types.ints.positive;
        default = 25;
        description = ''
          zram device size as a percentage of RAM.

          Size this against RAM *minus* what the host has already committed.
          On a host that hands a fixed-size guest a large slice of RAM (s-nodus
          runs a 2048 MiB guest on 3.8 GiB) the percentage must be small: there
          is no `mem_limit` on some kernels, so zsmalloc growth is unbounded
          and competes directly with the guest.

          The old 50% device on l-esp sat at 79% occupancy -- a 15.5 GiB device
          holding 13.1 GiB of compressed anon on a 30 GiB machine.
        '';
      };

      priority = lib.mkOption {
        type = lib.types.int;
        default = 100;
        description = ''
          Swap priority. Higher is preferred, so this places zram *above* any
          disk swapfile and keeps the common case off the disk. The value must
          be greater than the swapfile's priority or the intent silently
          inverts; `swapDevices` entries that set no priority default to -1.
        '';
      };
    };

    tmpfs = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Mount `/tmp` as a size-capped tmpfs.

          Defaults to off on purpose: this option caps a tmpfs `/tmp` that the
          host already mounts, it does not create one. Hosts that currently put
          `/tmp` on the (rotated, disk-bounded) root subvolume have no
          high-order exposure to fix, and turning their `/tmp` into a RAM-backed
          mount would trade a disk bound for a RAM bound -- on s-nodus, a
          3.8 GiB board that already hands a fixed guest 2 GiB, that is a
          regression, not a fix.

          Where it *is* a tmpfs, it inherits half of RAM by default and is
          `shmem`, which is unmovable: it sits in the zone the buddy allocator
          has to find high-order blocks in. The cap is what stops a runaway
          build from turning every future order-6 allocation into a compaction
          attempt.
        '';
      };

      size = lib.mkOption {
        type = lib.types.str;
        default = "4G";
        description = ''
          Upper bound on the `/tmp` tmpfs. Absolute rather than a percentage,
          because the correct number is "more than the largest legitimate build
          writes, less than the RAM that must stay free" -- a percentage of RAM
          on a small board is either meaningless or too large to help.

          Do not size this under what the host's own builds need: the Nix
          daemon uses `TMPDIR` (default `/tmp`) and an exhausted `/tmp` fails
          builds in a way that looks like a disk-full error.
        '';
      };

      nrInodes = lib.mkOption {
        type = lib.types.either lib.types.ints.positive lib.types.str;
        default = 262144;
        description = ''
          Inode ceiling on the `/tmp` tmpfs. tmpfs charges one inode per file
          against RAM, so an unbounded count makes `size` alone an incomplete
          cap.
        '';
      };
    };

    swappiness = lib.mkOption {
      type = lib.types.ints.between 0 200;
      default = 10;
      description = ''
        `vm.swappiness`. Lowered from the kernel default of 60 so anonymous
        memory is not pushed into zsmalloc while reclaimable pagecache sits
        idle -- the l-esp case had 10.8 GiB of reclaimable pagecache available
        and still filled the compressed device.
      '';
    };

    vfsCachePressure = lib.mkOption {
      type = lib.types.ints.positive;
      default = 150;
      description = ''
        `vm.vfs_cache_pressure`. Raised above the default 100 because dentry/
        inode slab was the specific 4.3 GiB that blocked compaction on l-esp.
        At 100 that slab outlives the pagecache that could be dropped instead,
        and `drop_caches` restored order-6 blocks only for the slab to refill
        within seconds.
      '';
    };

    minFreeKbytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 131072;
      description = ''
        `vm.min_free_kbytes`. The kernel default is scaled by the order-0 zone
        size, so it reserves scattered pages rather than a contiguous pool.
        Raising it keeps kswapd working before the allocator is already out of
        order-6 blocks.
      '';
    };

    watermarkScaleFactor = lib.mkOption {
      type = lib.types.ints.positive;
      default = 200;
      description = ''
        `vm.watermark_scale_factor`. Widens the gap between the min/low/high
        watermarks (default 10 = 0.1% of the zone), so kswapd starts earlier
        and has a usable window instead of reacting at the min watermark.
      '';
    };

    watermarkBoostFactor = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = ''
        `vm.watermark_boost_factor`. Set to 0, i.e. disabled, on the evidence:
        at the kernel default of 15000 it did fire (`boost:193272kB` observed
        on l-esp) and still could not satisfy an order-6 request, while burning
        reclaim cycles that made the next allocation more likely to fail.

        Raise this only with a measurement that shows it helping; it is not a
        "more is safer" knob.
      '';
    };

    journald.systemMaxUse = lib.mkOption {
      type = lib.types.str;
      default = "1G";
      description = ''
        `SystemMaxUse` for the persistent journal. Unbounded, the journal is
        3.9 GiB on l-esp and 724 MiB on s-nodus -- all of it reclaimable
        pressure that competes with the high-order pool for no benefit, since
        nobody reads a month of logs from a laptop that rotation has already
        made ephemeral.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      # zram and the swapfile are ordered by priority, not by declaration
      # order. Asserting it means a host cannot silently invert the intent by
      # explicitly setting a swapfile priority at or above zram's.
      #
      # Only an explicit `priority` is compared: the swap module leaves it
      # `null` unless a host sets one, and `null` means "do not pass `-p` to
      # swapon", i.e. the kernel's own default. That default is below any
      # positive priority, and asserting a specific kernel number here would
      # encode a detail this repo does not control.
      assertions = [
        {
          assertion = lib.all
            (
              dev:
              dev.priority == null || dev.priority < cfg.zramSwap.priority
            )
            config.swapDevices;
          message = ''
            local.hardware.memory.zramSwap.priority (${toString cfg.zramSwap.priority})
            must exceed every explicitly-set swapDevices priority, or the kernel
            prefers the disk swapfile over zram and the fast path is never used.
          '';
        }
      ];

      zramSwap = {
        enable = cfg.zramSwap.enable;
        inherit (cfg.zramSwap) memoryPercent priority;
      };

      boot.kernel.sysctl = {
        "vm.swappiness" = cfg.swappiness;
        "vm.vfs_cache_pressure" = cfg.vfsCachePressure;
        "vm.min_free_kbytes" = cfg.minFreeKbytes;
        "vm.watermark_scale_factor" = cfg.watermarkScaleFactor;
        "vm.watermark_boost_factor" = cfg.watermarkBoostFactor;
      };
    }

    # The journal bound is spelled per nixpkgs generation: 26.11 replaced
    # `services.journald.extraConfig` (a freeform `lines` blob) with the
    # structured `services.journald.settings.Journal`. On 26.11 `extraConfig` is
    # a `mkRemovedOptionModule` stub -- it still *exists* as an option, so
    # `options ? ...` cannot detect it, but defining it is an evaluation error --
    # while `settings` does not exist at all on 26.05. Both spellings carry the
    # same `journald.conf` key, so the policy is identical and only the syntax
    # follows the tree.
    (lib.optionalAttrs (lib.versionAtLeast lib.trivial.release "26.11") {
      services.journald.settings.Journal.SystemMaxUse = cfg.journald.systemMaxUse;
    })

    (lib.optionalAttrs (lib.versionOlder lib.trivial.release "26.11") {
      services.journald.extraConfig = ''
        SystemMaxUse=${cfg.journald.systemMaxUse}
      '';
    })

    # Wrapped whole rather than per-attribute: `lib.mkIf` around a bare
    # `fileSystems."/tmp"` attribute would leave the mount defined with every
    # field unset, which is an evaluation error and not "no mount".
    (lib.mkIf cfg.tmpfs.enable {
      fileSystems."/tmp" = {
        device = "tmpfs";
        fsType = "tmpfs";
        options = [
          "defaults"
          "size=${cfg.tmpfs.size}"
          "nr_inodes=${toString cfg.tmpfs.nrInodes}"
        ];
      };
    })
  ]);
}
