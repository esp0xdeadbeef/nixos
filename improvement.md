

# NixOS Repo Improvement Plan

This is a planning note only. Do not implement these changes while the current
repository changes are still being validated.

Everything here is **open work**. Completed migrations (the `relativeRepo`
helper, the `cudaCache` module, the nixos-shell VM host profile, the LLM
profiles, removal of `outPath`) have been dropped from this document — do not
re-add them as proposals. If a step below is finished, delete it rather than
leaving it as history.

## Current Structure

The repo originated from Misterio77's `nix-starter-configs` and evolved into an
active personal + production config. That history is useful context, but the
structure should now be treated as a deliberate design, not a starter template.

The flake owns host discovery. `flake.nix` scans these roots and creates every
`nixosConfigurations` entry automatically:

- `nixos/laptop`
- `nixos/server`
- `nixos/virtual-machine/nixos-shell-vm`
- `nixos/virtual-machine/dedicated-vm`
- `nixos/virtual-machine/nixos-anywhere`

There is one arch override (`hostSystems`), for the non-x86 laptop. Do not
replace discovery with a hand-maintained host list.

The broad areas:

- `nixos/`: concrete hosts, hardware, service stacks, VM definitions.
- `home-manager/`: per-user Home Manager configs plus shared snippets.
- `library/`: helpers only; the old `library/01-general` bundle has been split into named profiles and deleted.
- `profiles/`: named NixOS and Home Manager profiles; the main reusable layer.
- `modules/nixos` and `modules/home-manager`: exported module surfaces.
- `overlays/`, `pkgs/`, `secrets/`: overlays, local packages, SOPS data.

## Progress Since The Last Revision

Recorded so the remaining work can be scoped correctly.

- **The `library/01-general` catch-all bundle has been split and deleted.** Its
  modules now live in focused `profiles.*` bundles; no host references the old
  tree.
- **The named-profile layer exists and is the live path.** `profiles/nixos/`
  now carries `base`, `core`, `boot`, `desktop`, `containers`, `editors`,
  `packages`, `nixpkgs`, `nix`, `network`, `virtualization`, `workstation`,
  `server`, `laptop`, `llm`, `mail`, `web`, `sops`, `users`, `vm-host`, and
  more, all registered in `profiles/default.nix`. The "Proposed Target Layout"
  below is largely the shape that now exists; treat it as ratification, not a
  proposal.
- **`modules/nixos` carries real modules** (`container-network-defaults`,
  `container-profile`, `cuda-cache`, `local-users`), not placeholders.

Two regressions worth naming because they recur: commits that claim to remove a
stale host stub have twice been undone by an unrelated "also add ..." line in a
later mixed commit (`fd716cf5`/`21cb4f96` undone by `4da3a04f`). Both stub
hosts were re-removed in `d87b816c` and `0fa2eb3c`. Keep stub removal commits
single-purpose and check `git log --diff-filter=A` before re-touching them.

## Open Problems

> **Status note.** The subsections below are the original measurements and are
> kept for their evidence, not as a current to-do list. The authoritative
> remaining list is "Staged Cleanup Plan" below, which marks each open item as
> ordinary work or BLOCKED.

These are the things still worth changing. Each maps to a cleanup step below.

### Host naming (routers)

The router VMs are named along two independent axes — **site** and **stability
posture** — but the names encode neither consistently. The sites are
`esp0xdeadbeef.neon` and `esp0xdeadbeef.cobalt` (`prod-network/prod/intent.nix`
lines 174 and 1984). The posture axis is "tracks unpinned `main`" versus "pinned
to the `-prod` network inputs".

| Host | `modelSource` | network-* inputs | Site it renders |
|---|---|---|---|
| `s-router-cobalt-new` | `prod-network/testing` | stable (`network-*`) | cobalt |
| `s-router-cobalt-prod` | `prod-network/prod` | `-prod` pinned | cobalt |
| `s-router-prod` | `prod-network/prod` | `-prod` pinned | **neon** |
| `s-router-neon` | `prod-network/testing` | stable (`network-*`) | neon |
| `s-router-cobalt` | `prod-network/testing` | stable (`network-*`) | cobalt |
| `s-router-legacy-prod` | `prod-network/current` | `-legacy-prod` | neon (frozen) |

The defect is the neon pair. `s-router-prod` is the prod-pinned **neon** router
but carries no site in its name, and `s-router-neon` is the unstable neon router
without the posture suffix. This is not inferred from the directory names: each
host pins its site explicitly via `inventoryFileName`, and
`s-router-prod`, `s-router-neon`, and `s-router-legacy-prod` all select
`inventory-neon.nix`, while the three cobalt hosts select
`inventory-cobalt.nix`. Cobalt got the naming right (`-new` vs `-prod`); neon did
not. Naming should be `<site>-<posture>` throughout:

- `s-router-prod` → `s-router-neon-prod`
- `s-router-neon` → `s-router-neon-new`
- `s-router-cobalt-prod`, `s-router-cobalt-new`: already conformant
- `s-router-cobalt`: overlaps `s-router-cobalt-new` (same lab source, same
  stable inputs); decide whether it is the site's dev box or drop it
- `s-router-legacy-prod` → `s-router-neon-legacy-prod` if kept

Two constraints before acting. First, `productionSelector = hostName` and
`selectorFile` both embed the host name, so a rename touches the host directory,
`hostSystems` entries in `flake.nix`, the `nixos-shell` build mapping, every
`sops` path keyed by host name, and the rendered `networking.hostName` inside
secrets-adjacent files — this is not a `git mv`. Second, `s-router-prod`,
`s-router-legacy-prod`, and everything under `prod-network/{prod,current}/` are
protected: do not start this rename without explicit, per-session permission
naming the exact files.

**Status: recorded, deliberately NOT executed.** `s-router-prod` is the live
router at the neon site. Renaming it is a deploy-time change to a running host,
not a refactor: it renames the machine, rewrites secrets paths, and invalidates
the rendered identity the site currently depends on. **Do not rename
`s-router-prod` while it is the box in service.** Treat this section as the
target scheme to adopt at the next moment the neon router is rebuilt from
scratch (next clean reinstall, or a planned maintenance window with a rollback
path), not as a task on the cleanup list. Step 11 below is gated on that and must
not be scheduled against a live site.

Also note the naming lies about content in one direction: `s-router-cobalt-prod`
renders the `access-*` + `core-vpn-onyx/opal` set while `s-router-cobalt` renders
`core-vpn-garnet-cobalt` as well, so "prod" and "dev" differ in VPN cores, not
just pinning. Settle what each host is *for* before renaming, or the rename just
moves the ambiguity.

### Conventions

- AGENTS.md prescribes top-level modules as `{ pkgs, lib, config, inputs, ... }`
  and feature flags via an `enable` boolean, but only a minority of `.nix` files
  use `mkOption` / `mkEnableOption`, and many `profiles/*` files are bare
  `imports` aggregators with no option. Decide whether the option convention
  applies to new modules only or retroactively, and write that down.

  **Decision (2026-11-28): applies to new option-bearing profiles only, not
  retroactively.** A profile that gates real configuration gets
  `local.<area>.<name>.enable = lib.mkEnableOption` and, when it configures
  more than one thing, per-setting options with defaults. A profile that is
  purely an `imports` aggregation (e.g. `profiles/nixos/workstation/full.nix`,
  `profiles/nixos/workstation/pentesting.nix`) stays a bare aggregator: adding
  an `enable` there would only make callers write `enable = true` next to the
  import. Do not churn existing profiles to satisfy the convention.

  Corollary for shared state: a feature must not be discovered by another
  module inspecting `config.environment.systemPackages` or another module's
  `enable` flag. The feature declares what it needs at its own boundary
  (`local.impermanence.contributions.<name>` is the current example) and the
  consumer merges. `profiles/nixos/impermanence/default.nix` no longer guesses
  Steam presence; `profiles/nixos/gaming/steam.nix` owns that contract.

### Per-host duplication instead of profiles (full-fleet migration)

**Status: open. Boot/Secure Boot is done for all four Lanzaboote hosts
(2026-12-04); the category sweep below is not.**

Everything a machine shares with its siblings should come from a profile; a host
file should state only the facts that belong to that machine. The tree does not
follow this, and the drift is not cosmetic — it produces settings that are
contradictory or inert, and copies of the same value that disagree.

Worked example, done for `l-envil` (`profiles/nixos/boot/lanzaboote.nix`):

- Four hosts wired Lanzaboote by hand — `l-envil`, `l-esp`, `s-tau`, `s-sigma`
  — in four files that repeated `boot.lanzaboote.enable`,
  `boot.loader.efi.canTouchEfiVariables`, and a "stock systemd-boot must not
  also install itself" guard.
- `l-esp` carried the guard **twice**: live in `hardware/lanzaboote.nix`, and
  commented out in `hardware/bootloader.nix`. Dead copy.
- The guard was `boot.loader.systemd-boot.enable = lib.mkForce false`, which
  turned out to be `mkForce` over an option whose own default is already
  `false`, with exactly one definition in the whole tree. It was preserving
  nothing. Kept as a plain `false` in the profile so a future conflict fails
  loudly rather than being silently overridden on a bootloader.
- `pkiBundle` had drifted into three spellings: `/etc/secureboot` (`l-esp`
  README), `/persist/var/lib/sbctl` (laptops), `/persist/etc/secureboot`
  (servers). It was never a decision — `/var/lib/sbctl` is where sbctl writes,
  and the server provisioning docs create that path and then **copy** it to
  `/persist/etc/secureboot` purely so the old config line finds it. Two of the
  three locations exist to satisfy a string. The profile now defaults to the
  real one.
- Net effect for `l-envil`: enabled, guard, EFI-variable and bundle path moved
  to the profile; the host keeps only `autoGenerateKeys = true`. Every effective
  value is unchanged — verified by evaluating before/after, not by reading.
  `configurationLimit` then followed into the profile as one fleet-wide 12
  (`dell-vm-host`'s 12 absorbed, the laptops' 15 dropped), chosen against the
  smallest ESP rather than the largest.

**Scope: the four Lanzaboote hosts, all migrated (2026-12-04).** `l-envil`,
`l-esp`, `s-tau`, `s-sigma`. The other hosts in this list were checked and are
**correctly out of scope**, which is why the "full fleet" version of this task
is smaller than it looks:

| host | boots via | why not in the Lanzaboote profile |
| --- | --- | --- |
| `l-portal` | stock systemd-boot | **aarch64** (X13s). Lanzaboote is x86-only. Unlocks root with a Clevis `sss` chain, t=2 over a Tang share + a PCR-7 TPM2 share — stronger than the x86 TPM-only scheme, and a wholly different mechanism. |
| `l-portal-unstable` | stock systemd-boot | same host on 27.05; already correct. |
| `s-gamma` | stock systemd-boot | no Secure Boot. |
| `s-nodus` | stock systemd-boot | no Secure Boot. |

**Also verified while migrating (do not re-derive):** the s-tau and s-sigma
motherboards have **no TPM** (`bootctl status` on s-sigma: `TPM2 Support: no`,
`Measured UKI: no`, but `Secure Boot: enabled (user)`). They sign UKIs and
enforce Secure Boot without a TPM, which is why `autoGenerateKeys = false` is
correct there — there is nothing to seal and the bundle is pre-provisioned.

**The `pkiBundle` switch was checked on disk, not assumed.** All four now take
`/persist/var/lib/sbctl`. Evidence per host:

- `l-envil`: `/persist/var/lib/sbctl` is the only bundle that exists;
  `/etc/secureboot` does not exist.
- `s-sigma`: both paths present and byte-identical (`diff -rq` clean).
- `s-tau`: both present, every key byte-identical **but**
  `/persist/etc/secureboot/files.json` is *empty* while
  `/persist/var/lib/sbctl/files.json` is the live sbctl signing ledger. The old
  path was never the one signing; the duplicate under `/persist/etc/secureboot`
  can be deleted from the s-tau and s-sigma README provisioning steps.
- `l-esp`: follows the laptop convention; not individually reachable (its
  sibling `l-envil` was checked).

**ESP sizing is the real constraint, not the generation number.** Measured
2026-12-04 on l-envil: Lanzaboote writes **two UKIs per generation** (the main
one plus each specialisation, e.g. `upgrade-firmware`) but each UKI is only
~194 KiB — it is the *kernel + initrd* behind it that costs ~55 MiB per
generation. A 1 GiB ESP therefore holds ~12-15 generations and no more. l-envil
was found at 100% full (7.8 MiB free) with 15 generations, of which **591 MiB
was not Lanzaboote at all**: `/boot/kernels` held 16 stray bzImage/initrd pairs
(kernels 6.18.38-6.18.44) plus `grub/`, `background.png` and
`converted-font.pf2`, all left from the pre-Lanzaboote era and all dated 15 Aug.
Nothing referenced them — no `loader/entries` exist, the running system booted a
UKI, and UKIs are self-contained. Clearing them and growing the ESP to 2 GiB
(moving the 72 GiB LUKS swap, which sits at the ESP's exact end with a
zero-sector gap and holds no data) left `/boot` at 422 MiB used / 1.6 GiB free.

Two lessons for the rest of the fleet: **check `/boot` for pre-Lanzaboote
orphans before trusting a "boot is full" symptom**, and size the ESP at 2 GiB —
the Dell servers already are, which is why they never hit this.

Remaining work in this area:

1. **Sweep category by category**, not file by file: for each `hardware/*.nix`
   in a host directory, ask whether two or more hosts of that category set the
   same thing. The repeated TPM2 enable pair moved into
   `profiles/nixos/boot/tpm2.nix`; what remains is checking genuinely per-host
   inline options such as `l-envil`'s `fileSystems."/".options` and
   `boot.extraModprobeConfig` for sibling duplicates.

Two rules to keep this from becoming churn:

- A host keeps anything that is genuinely per machine: key paths that differ
  because the *disk* differs, generation counts tied to an installed `/boot`,
  hardware-specific modules. Migrate only what two siblings already duplicate.
- Migrate one host per commit, with a before/after evaluation of the affected
  options in the message. "It builds" is not verification that the fleet did not
  shift.

### The dendritic pattern: not used here (evaluated, deliberately deferred)

**Status: NOT in use.** Verified 2026-11-11 against the tree, not against
memory or the word appearing anywhere:

| Dendritic hallmark | This repo |
| --- | --- |
| `import-tree` (auto-import every `.nix` by path) | 0 occurrences |
| `flake-parts`, `flake-file`, `easy-hosts` | 0 occurrences |
| Modules self-describing via `flake-file` / `class = "nixos"` | absent |
| Single-argument `{ inputs, ... }` modules; `flake.nix` as declarative index | no |
| Feature modules discovered by directory walk | no — explicit `imports = [ ... ]` |
| The word "dendritic" in comments or docs | 0 occurrences |

The two markers that *do* appear are false positives and were checked
individually: `_module.args` (23 hits) carries renderer/profile arguments
down a module tree (`_module.args.sRouterProdProfile`, `mailboxSets`, …), which is
ordinary NixOS module practice; `class =` (21 hits) is a `mkOption` on
`profiles/nixos/nix/remote-builder-client.nix` and device-class strings in
`prod-network/*/inventory-cobalt.nix`, not the dendritic `class`
module-system attribute.

What the repo actually is: **explicit imports + profiles**. Hosts are wired
explicitly at `flake.nix:547` (`nixpkgs.lib.nixosSystem`), every feature dir has
its own `default.nix` gating imports on an `enable` flag, and `library/` is
reached through named profiles. That is the layout AGENTS.md describes, and it
is internally consistent.

Why not adopt it now, and why it is written down instead of done:

- It is a **whole-tree restructuring**, not a migration of one directory. It
  inverts the ownership model: every file becomes self-contained and
  auto-imported, so `flake.nix` stops listing hosts and becomes an index. That
  makes the diff unbounded and it touches the boot path of every machine.
- It conflicts with two live, load-bearing properties of this tree: (1)
  protected `prod-network/{prod,current}/` surfaces must not be reshuffled as a
  side effect, and (2) `s-nodus` and the router VMs currently depend on
  *ordered* imports and `mkForce`/`lib.mkAfter` overrides between
  `cobalt-bridges.nix`, `vm-host.nix` and the renderers. `import-tree` makes
  import order path-sorted, so an override that today wins by import order can
  silently lose. That class of regression lands on a running site.
- Its main win (no more hand-maintained `imports = [ … ]` lists) is **exactly
  the problem this repo does not have**: the lists are already small and
  profile-mediated, while the real friction documented above is convention
  drift (`mkEnableOption` minority), a formatter gate that does not gate, and
  duplicate bundles — none of which dendritic fixes.
- It would also hide explicit module arguments (`inputs`, `relativeRepo`,
  `profiles`, `name`) behind a single `{ inputs, ... }` signature, which is a
  readability *loss* for a tree whose modules take nine named arguments on
  purpose.

Precondition before this is ever considered: finish the Staged Cleanup Plan,
then re-evaluate. If it is adopted later, do
it as a from-scratch rebuild of one leaf host (a disposable VM such as
`nixos-shell-vm/`), measure whether import order actually changed any effective
config, and only then touch anything with a site attached.

### Tooling

- The formatter gate does not gate. The `formatter` in `flake.nix` runs
  `nixpkgs-fmt .` with no arguments (it *formats*, it does not *check*), and the
  explicit-file path exits 0 with `No .nix files supplied; skipping formatter.`
  when handed no `.nix` file. Nothing enforces the AGENTS.md formatting rule, and
  the tree has drifted. Fix the wrapper, then clear the drift.

### Repo hygiene

- Stale local refs: seven local branches (`backup-pre-scrub`,
  `backup/pre-push-20260830`, `backup/pre-rebase-20261006-1841`, `merged-main`,
  `s-router-test-prod-safe`, `work-laptop-merge-base`, plus `main`) and **two**
  live stashes: `stash@{0}` `tang-migration-wip` (2026-10-24) and `stash@{1}`
  `WIP intent revert captured before restore` (2026-09-17). `stash@{1}` sits on
  top of protected `prod-network` intent and must be resolved explicitly before
  further network work, not left dangling. There are still no tags, so these
  branches hold the only refs to that history; delete them only after confirming
  nothing unique is lost.

### Memory reclaim policy is absent, and it costs wifi (l-esp case study)

There is **no** `vm.*` sysctl configuration anywhere in the repo (`grep -rn
'"vm\.' --include=*.nix` returns nothing), and swap/zram policy is duplicated
per host with three different values:

| Host | zram | swapfile | `vm.*` tuning |
|---|---|---|---|
| `l-esp` | `memoryPercent = 50` (`hardware/btrfs-scrub.nix`) | 45 GiB (`hardware/suspend-to-disk.nix`) | none |
| `s-nodus` | `memoryPercent = 100` (`default.nix`) | 64 GiB | none |
| `l-envil` / `l-portal` | none | none | none |

`/tmp` is a bare tmpfs on every laptop, inheriting half of RAM with no size cap.

#### Symptom

`l-esp` (30 GiB, i7-12850HX) reported 329 `wlp0s20f3` wifi auth/deauth events and
**313 `page allocation failure`** plus **458 `Tx queue alloc failed`** across one
7.5-day boot. All 35 recorded failures were order-6 (256 KiB contiguous) in
`iwl_pcie_txq_alloc`, driven by `iwl_mvm_add_new_dqa_stream_wk` — i.e. every new
station/stream. When `iwl_mvm` cannot get its TXQ, the STA stream is never set
up, traffic stalls, and the connection tears down. It surfaces as "wifi
flapping" and gets misattributed to router rebuilds.

#### Actual cause (measured, not inferred)

Not memory exhaustion and not an out-of-tree driver:

- `MemAvailable` was 13-16 GiB throughout; PSI memory `full avg300 = 0.01`; no
  OOM kills. `iwlwifi`/`iwlmvm` are **in-tree**
  (`/run/booted-system/kernel-modules/.../iwlwifi.ko.xz`). Kernel taint is
  `4097` = `P|O`, contributed **only** by `nvidia`, `nvidia_drm`,
  `nvidia_modeset`, `nvidia_uvm` — unrelated to wifi.
- It is **fragmentation**. At failure time `Node 0 Normal` had ~1.0 GiB free
  while the buddy allocator showed **zero blocks above order-3**:
  `441073 238919 55988 7580 0 0 0 0 0 0 0`.
- Compaction is not idle — `compact_daemon_wake 516206`, 1.25e9 pages scanned,
  against `compact_success 468` / `compact_fail 1271` and
  `allocstall_movable 1155047`. Forcing `compact_memory` made it *worse*
  (441k → 18k free pages) and still produced no order-4+ block.
- The blocker is **reclaimable slab**. `SReclaimable` was 4.3 GiB (dentry/inode),
  `vfs_cache_pressure` at its default 100. `drop_caches` immediately restored
  order-4/-5/-6 (166 order-6 blocks) — and slab was back at 4.2 GiB within
  seconds, re-fragmenting the zone. Combined with 13.1 GiB of compressed anon
  held in zsmalloc (unmovable, in-zone) and 2.5 GiB of tmpfs `shmem` in `/tmp`,
  the high-order pool never survives long enough for `iwlwifi` to use it.

So the config is "decent" in the sense that nothing is on fire, but it has no
memory-reclaim policy at all, and the default swappiness=60 pushes anon into
zsmalloc instead of reclaiming the slab that actually blocks the allocation.

#### Gaps to fix

1. **No shared memory profile.** Create `profiles/nixos/hardware/memory.nix`
   (and route `intel-workstation`, `l-envil`, `l-portal`, `s-nodus` through it)
   that owns zram, swapfile, tmpfs caps, and the `vm.*` sysctls in one place.
   Three hosts currently pick three different zram values for no documented
   reason.
2. **zram sizing.** `memoryPercent = 50` on a 30 GiB host yields a 15.5 GiB
   device that is currently 79% occupied. Cap zram by *actual* memory used, not
   device size, and drop to ~25% so compressed anon stays a fraction of RAM.
3. **No high-order reserve.** `min_free_kbytes = 67584` is order-0 scaled;
   nothing keeps a contiguous pool available. Raise it and widen the kswapd
   window (`watermark_scale_factor`).
4. **`watermark_boost_factor = 15000` is counterproductive here** — it fires
   (`boost:193272kB` observed) and still cannot satisfy order-6, burning reclaim
   cycles. Set to 0 on hosts running `iwlwifi`.
5. **`swappiness = 60`** lets anon fill zsmalloc while 10.8 GiB of reclaimable
   pagecache sits idle. Lower it.
6. **`vfs_cache_pressure = 100`** does not push dentry/inode slab out under
   this workload; the 4.3 GiB slab is what blocks compaction. Consider raising
   it (and/or bounding slab) so reclaimable slab does not monopolize the zone.
7. **`/tmp` is an uncapped tmpfs** (`fileSystems."/tmp".device = "tmpfs"` in
   three host files, no `size=`). 2.1-2.5 GiB of `shmem` was resident and is
   unmovable. Add a size cap and a `nr_inodes` cap.
8. **`systemd-oomd` is enabled with an empty config** (default
   `oomd.conf` = `[OOM]` only), so its default thresholds can never fire on this
   workload. Either configure thresholds against the measured PSI numbers or
   drop it in favour of a policy that matches the failure mode.
9. **`journalctl --disk-usage` was 3.9 GiB** with `Storage=persistent` and no
   `SystemMaxUse`; combined with unbounded slab this is more reclaimable
   pressure than the high-order pool tolerates.

#### Verification recipe

These are the checks that produced the diagnosis; use them to prove a fix:

```sh
# 1. Is it fragmentation? high-order blocks vs. free pages
tr -s ' ' < /proc/buddyinfo | grep Normal   # zeros above order-3 => fragmented
# 2. Is compaction even trying?
grep -E 'compact_|allocstall' /proc/vmstat  # high daemon_wake + low success
# 3. Is reclaimable slab the blocker?
grep -E 'SReclaimable|SUnreclaim' /proc/meminfo
sync; echo 1 > /proc/sys/vm/drop_caches       # order-6 reappears => slab
# 4. Confirm the consumer is iwlwifi and not a bad driver
dmesg | grep -c 'Tx queue alloc failed'
for m in /sys/module/*; do [ -s $m/taint ] && echo "$m: $(cat $m/taint)"; done
```

Do **not** treat `iwl_pcie_txq_alloc` failures as a hardware/`iwlwifi` bug until
`/proc/buddyinfo` shows order-6 availability. The driver is the victim.

### s-nodus (100.64.0.18): stale build, unpinned TSO guard, oversized zram

Same measurement pass, different host and a different failure profile. Board:
Banana Pi BPI-R4 Pro 4E, MediaTek MT7988A, **4 cores / 3.8 GiB**, kernel 6.18.60,
uptime at capture 25 min, hosting `s-router-cobalt-prod-vm.service` (QEMU,
`-m 2048`, `-smp 4`). The MT7996 wifi is out of scope (not mainline), so the
l-esp `iwlwifi` failure mode cannot occur here.

`vm.*` is **entirely default** here too, identical to l-esp:

```
vm.swappiness = 60          vm.min_free_kbytes = 45056
vm.watermark_boost_factor = 15000   vm.watermark_scale_factor = 10
vm.vfs_cache_pressure = 100 vm.compaction_proactiveness = 20
vm.overcommit_memory = 0    vm.panic_on_oom = 0
```

Unlike l-esp there is **no** fragmentation and no allocation failure
(`page allocation failure` count 0, taint 0, `allocstall_*` all 0, `pgsteal_*`
all 0). The cost here is **CPU**, not memory:

- PSI CPU `some avg300 = 33.24`, `avg60 = 47.33`.
- `vmstat` shows `gu` (guest) at **20-31%** and `sy` at **12-27%** on 4 cores.
- `qemu-system-aa` at ~301% CPU for a 2048 MiB VM, with `CPUAffinity=` empty
  and `Nice=0` — the VM competes with everything else on all 4 cores.

#### Findings

1. **The running system is a month stale and the TSO/GSO guard is not active.**
   `network.nix` defines `systemd.services.mtk-eth-tso-off`, and it is present
   in current flake HEAD:

   ```sh
   nix eval .#nixosConfigurations.s-nodus.config.systemd.services \
     --apply builtins.attrNames | grep mtk   # -> "mtk-eth-tso-off"
   ```

   But on the host that unit **does not exist**:

   ```sh
   systemctl status mtk-eth-tso-off   # Unit mtk-eth-tso-off.service could not be found
   sudo ls /run/current-system/etc/systemd/system/ | grep -i mtk   # (nothing)
   ```

   and the offloads it is supposed to disable are **on** on every port:

   ```
   eth1/eth2/end0: tx-tcp-segmentation: on, generic-segmentation-offload: on
   ```

   Current system: `nixos-system-s-nodus-sd-card-26.05.20261105.c56a87d`
   (generation 72, 2026-11-08 02:02). `network.nix` was written 2026-10-07 in
   `e4156dc6`. So the guard is deployed in git but **not on the board**. This is
   silent drift, not a code bug — and it matters because the comment in
   `network.nix` declares the MT7988 TXD-ring corruption (0x77777777 poison, TX
   timeout) is only *avoided* by this guard. The board is currently running
   without its documented mitigation.

   **The kernel patches 981/982 are themselves correct — verified, not assumed.**
   They apply cleanly to the 6.18.60 source the config actually builds:

   ```sh
   # base is 6.18.60, patches claim a 6.18.55 rebase
   nix eval --raw .#nixosConfigurations.s-nodus.pkgs.linux_6_18.version  # 6.18.60
   patch -p1 --dry-run < .../981-...tx-timeout.patch   # all hunks OK, offset -263
   patch -p1 --dry-run < .../982-...warm-reset-fix.patch # hunk OK, offset -386
   ```

   and both are wired into the build:

   ```sh
   nix eval --json .#nixosConfigurations.s-nodus.config.boot.kernelPackages \
     .kernel.kernelPatches --apply 'ps: map (p: p.name) ps'
   # -> [..., "mtk-eth-tx-timeout-single-dev-recovery", "mtk-eth-warm-reset-poll-fix"]
   ```

   The running module is provably the *unpatched* 6.18.60: decompiling it shows
   the old `"transmit timed out"` and `"warm reset failed"` strings and **not**
   981's `"stalled with no FE error"` or 982's deasserted-poll path. Unpatched
   6.18.60 has those strings at `mtk_eth_soc.c:3366` and `:3995`; the 981 hunks
   land exactly there. So: **patches good, build config good, deployment stale.**
   Nothing to fix in the patch set — only the generation on the board.
2. **zram is sized at 100% of RAM with no cap.** `zram-generator.conf` is
   `zram-size=100 / 100 * ram`, from `zramSwap.memoryPercent = 100` in
   `nixos/server/s-nodus/default.nix`. On a 3.8 GiB board that is a 3.8 GiB
   device. `/sys/block/zram0/mem_limit` is **not exposed** by this kernel build
   (`ENOENT`), so there is no hard ceiling on zsmalloc growth — on a board whose
   entire job is to host a 2 GiB VM, compressed anon competes directly with it.
   Contrast `l-esp` (`memoryPercent = 50`, priority 100): three hosts, three
   different zram policies, none documented.
3. **zram priority 5 is below the swapfile (-2).** Kernel swaps to the
   *higher* priority first, so zram wins here, which is the intent — but the
   pair `(100, prio 5)` and `(50, prio 100)` across two hosts means the
   documented intent differs per host with no written rationale.
4. **Swap is completely unused** (0 B of 67 GiB) while 1.58 GiB `AnonPages`
   sits resident on a 3.8 GiB board. Not wrong today, but it means the zram
   sizing has never been exercised — the first time it is, it will be under VM
   pressure, which is the worst moment to discover the bound is absent.
5. **`systemd-oomd` enabled, config empty** (`/etc/systemd/oomd.conf` =
   `[OOM]` only), same as l-esp. With `ManagedOOMMemoryPressure=auto` and no
   PSI pressure observed, it will never act; if zram does fill, it fires late
   and picks a victim by cgroup rather than by the VM's importance.
6. **No CPU isolation for the router VM.** `CPUAffinity=` empty, `Nice=0`,
   `IOSchedulingClass=2`. A 4-core/4-vCPU VM with no reservation will starve the
   host's own netdev/softirq path under load — which is the one path the board
   exists to serve. This is the actual explanation for `some avg60 = 47%` PSI CPU
   on a machine with no page failures.
7. **Journal is unbounded** (`Storage=persistent`, no `SystemMaxUse`):
   724 MiB here, 3.9 GiB on l-esp. Smaller absolute impact on this board but the
   same missing policy.

#### Gaps to fix

1. **Rebuild and re-activate s-nodus first.** Until generation 72 is replaced,
   everything in `network.nix` is `improvement.md` fiction, not deployed state —
   including the now-fixed TSO guard assertion and the already-correct kernel
   patches 981/982. This is also the cleanest test of whether the `aarch64`
   builder path from l-esp still works (it did during this investigation: the
   unit built on `s-sigma-builder`). Confirm with
   `systemctl status mtk-eth-tso-off` **and**
   `ethtool -k eth1 | grep tcp-segmentation-offload`, plus
   `xzcat .../mtk_eth.ko.xz | strings | grep 'no FE error'` to prove 981 landed.
2. Merge s-nodus into the shared `profiles/nixos/hardware/memory.nix`
   (step 14 above). It is the host most exposed to the zram decision, because
   the VM's working set is a large fraction of RAM.
3. Size zram against RAM *minus* the VM reservation, not total RAM. With a
   fixed 2048 MiB guest, `memoryPercent` should be a small fraction, not 100%.
4. Add CPU allocation for the VM: either pin the vCPUs and leave core 0 for
   host netdev/softirq, or set `Nice`/`CPUWeight` on the VM slice. Measure with
   `vmstat 1` `gu`/`sy` and `/proc/pressure/cpu` before and after.
5. Bind journald like l-esp (`SystemMaxUse`).
6. **Verify the TSO guard actually applies.** — **DONE (code fix applied).**
   `nixos/server/s-nodus/network.nix` now asserts the result instead of ending
   every call in `|| true`. The unit reads back
   `tcp-segmentation-offload` and `generic-segmentation-offload` per interface
   and exits non-zero if either is not `off`, and it `partOf`
   `systemd-networkd.service` so a networkd restart (which is what a netdev
   stop/start does, including patch 981's per-netdev recovery) re-applies it.
   Verified: the readback expression returns `on` against today's host (i.e. it
   would have caught the drift) and `off` immediately after
   `ethtool -K eth1 tso off gso off`. Still outstanding: nothing in CI/SAT
   detects a *missing* unit, only a failing one — a rebuild that drops
   `mtk-eth-tso-off` entirely is still silent. Consider a SAT row for it.

#### Verification recipe (s-nodus)

```sh
# stale-build detection: config in HEAD but not on the host
systemctl status mtk-eth-tso-off --no-pager | head -3
sudo ethtool -k eth1 | grep -E 'tcp-segmentation-offload|generic-segmentation'
# CPU cost of the router VM (the failure mode here)
vmstat 1 5                      # gu / sy columns
cat /proc/pressure/cpu
systemctl show s-router-cobalt-prod-vm.service -p CPUAffinity -p Nice
# zram exposure (no mem_limit on this kernel => no ceiling)
zramctl; cat /sys/block/zram0/mm_stat
ls /sys/block/zram0/mem_limit   # ENOENT => unbounded
```

### Protected paths

- `prod-network/{prod,testing,current}/` are near-duplicate large trees
  (`intent.nix` alone is ~3.6k lines each, with matching inventory and per-device
  SOPS secrets). These paths are protected: do not read, edit, or move them
  without explicit, per-session permission naming the exact files. The
  duplication is recorded only so a single-source-of-truth design can be
  proposed deliberately later; do not act on it as a side effect of unrelated
  work. The table in "Host naming (routers)" was derived from host files and
  `flake.lock`, not by editing these trees.

### Build distribution and shared binary cache

The fleet rebuilds work that another host has already done. Builds are already
centralized onto the remote builders (s-sigma / s-tau, ssh-ng + binfmt), but the
resulting store paths never flow back to the other hosts as substitutable
artifacts, so each host rebuilds the same flake outputs locally.

Two things are true today and both matter for the design:

- `services.nix-serve` exists but is **not enabled anywhere**. The module
  `nixos/server/{s-sigma,s-tau}/cache-for-vms-and-lxc-containers/default.nix` is
  not imported by either host, and `/etc/nix/nix.conf` on s-sigma lists no
  loopback substituter, so nothing is being served. The module is also an
  unfinished sketch (it generates the signing key with a `make-key` service on
  every boot, which would invalidate all previously signed paths).
- Every physical host already reaches the builders over nebula for *building*,
  so the path for *substituting* is already there.

### The dedicated build-and-cache VM

**Status: proposal only. Nothing in this section exists in the repo yet** — no
`s-cache` host config, no `services.nixosShellVmManager` entry, no signing key in
SOPS, no `binary-cache.nix` profile.

The preferred shape is one dedicated guest on the big builder, not the hypervisor
root store. Working name `s-cache`: a new nixos-shell VM on s-sigma that would be
declared through `services.nixosShellVmManager` alongside the existing guests
(e.g. `s-router-prod`) so it is managed, restarted and supervised the same way.
Standing it up is step 12 of the action list.

Why a guest rather than serving s-sigma's own `/nix`:

- **Blast radius.** A prebuild/warm job that misbehaves can only fill the
  guest's disk, not the hypervisor's root store. Keeping a multi-hundred-GB
  fleet closure out of `/nix` on s-sigma also avoids fighting the host's GC.
- **Independent GC policy.** The cache can pin and retain fleet closures without
  changing when s-sigma collects its own garbage.
- **It is a real NixOS config**, so it is reproducible and rebuildable from this
  repo instead of a hand-tuned host directory.
- **Two failure domains.** s-sigma can reboot or reinstall without taking the
  cache with it — the guest is a store path, so it comes back.

Trade-offs to accept knowingly: the guest needs its own disk (a `virtio` disk on
`/persist`, sized to the fleet closure, NOT a bind-mount of the host store), and
it duplicates anything it builds rather than sharing s-sigma's already-built
paths. Mitigate the duplication by making s-sigma a substituter *for the guest*,
so the guest pulls instead of rebuilding what the host already has.

Resource shape (s-sigma measured: **64 cores, 503 GiB RAM, 2.7 TiB free on
`/persist`**):

- **Never 100%.** The intent is a cache that fills gradually, not a second
  build farm competing with interactive work and the router VMs. Cap the guest
  at a fraction of the host and cap Nix *inside* it independently:
  - guest `cores = 12` (of 64) and `memory = 48G` (of 503 GiB) — leaves the
    hypervisor, the router VMs and the interactive load untouched;
  - inside the guest, `nix.settings.max-jobs = 4` and `cores = 3`, so one
    rebuild cannot explode into 12-wide parallelism;
  - `systemd` `CPUQuota=75%` on the warm service and
    `IOSchedulingClass=idle` / `Nice=19`, so it yields to everything else;
  - this is the 80% rule in practice: **use at most ~80% of an allocated slice,
    and allocate a slice well under the host.** Never size the guest to the
    whole machine and rely on `nice` to save you.
- **Disk sizing.** Start at ~500 GiB for the guest store; measure the real fleet
  closure (`nix path-info -Sh ./result` summed over hosts) before committing to
  a size. s-sigma has 2.7 TiB free, so this is cheap to be generous with.

### Making it actually serve: the pieces

1. **Sign the cache once, with a key that persists.** Generate one keypair,
   store the private half in SOPS under the existing shared-secret convention
   (`secrets/general-*.yaml`, whose `.sops.yaml` rule already encrypts to every
   host key), and install it at a stable path. **Do not** regenerate per boot —
   every path signed by a previous key becomes untrusted. The existing
   `make-key` service in the VM/LXC module is exactly the bug to avoid.
2. **Serve over nebula, not loopback.** `services.nix-serve.enable = true` in the
   guest, bound to the guest's nebula address, with `secretKeyFile` pointing at
   the SOPS-installed key. Clients reach it as `http://100.64.0.<x>:5000`.
   The loopback-socket-plus-socat arrangement in the old module was a workaround
   for VMs that could not reach the host's port; with the guest on nebula it is
   unnecessary.
3. **Subscribe every host** through one shared profile
   (`profiles/nixos/nix/binary-cache.nix`) that sets `extra-substituters` and
   `extra-trusted-public-keys`. This is the same mechanism already used for
   cache.nixos.org, numtide and the CUDA cache, so it composes with them.
4. **Warm on a timer, not on demand.** A systemd timer in the guest enumerates
   `nixosConfigurations.<host>.config.system.build.toplevel` plus the flake's
   packages and `nix build`s them, so the cache is warm before a laptop asks.
   Run it nightly and let it be slow (`CPUQuota`, idle IO) — that is the whole
   point of the 80% cap.
5. **Keep GC from evicting it.** Pin the fleet closure with a root or
   `nix-store --add-root`, or the guest's GC will delete exactly the artifacts
   the cache exists to serve.
6. **Clients must fail soft.** A cache that is down must degrade to "build
   locally", never to "cannot rebuild". Every host keeps its normal
   substituters and `fallback = true`.

### Multi-site build coordination

Two sites each run an R730 (s-sigma, s-tau) as a builder. Independent prebuild
timers on both would race: each enumerates the same fleet closure and starts the
same derivations concurrently, and nix-serve offers no claim/lock protocol, so
duplicate work is the default. The rule is: **one build authority, the rest are
mirrors and fallbacks.**

- **Single prebuild authority.** Only one server runs the prebuild timer and
  owns "build the fleet". The other site runs no timer; it is a cache consumer
  and a fallback builder for when the authority is unreachable.
- **Cache replication, not independent building.** The mirror site warms by
  pulling, never by building: either lazy (its hosts list the authority as a
  substituter and the mirror keeps what it fetches) or eager (a timer on either
  side runs `nix store copy` of the fleet closure to the mirror's store over
  ssh-ng).
- **Local-first substituter ordering.** Each site's hosts list their own local
  mirror before the remote one, and both before cache.nixos.org (which already
  has priority 40). The LAN mirror serves the common case; the nebula link to
  the other site only serves cache misses.
- **Fallback builds still dedupe.** Keep `builders-use-substitutes = true`:
  when the authority's cache is reachable the fallback builder downloads the
  result instead of rebuilding; it only builds when the authority has nothing
  to offer.
- **True race elimination needs a coordinator.** If per-commit status and a
  single dispatch queue become necessary, Hydra is the tool: one queue runner
  dedupes jobs and hands them to machines, so two builders can never start the
  same job. The timer approach above is a cheap approximation, not a
  distributed scheduler.

**Failure behaviour.** The single authority only owns *proactive warming*, not
build capability. If it is down, nothing stops: hosts keep building locally or
offload to the fallback server (`fallback = true`), and both sites' nix-serve
mirrors keep serving whatever is already in their stores. What is lost is warm-
cache progress, plus a small window for duplicate work: the fallback may build
paths on demand while the authority is away, and when the authority returns it
must not rebuild those same paths. Symmetric substituters close that gap — each
server lists the other, so whoever builds a path first, the other downloads it.
Promoting the fallback to authority is a manual decision (or a healthcheck-gated
timer); only a coordinator (Hydra) makes failover automatic without
reintroducing a race window.

### What the builders actually do today (measured 2026-11-12)

Recorded because the design above depends on it and the current behaviour is not
what the config suggests.

| | `s-sigma` (`100.64.0.16`) | `s-tau` (`100.64.0.17`) |
|---|---|---|
| Cores | 64 | 64 |
| Load at time of check | **76** (oversubscribed) | 3.1 (96% CPU idle, 482 GiB RAM free) |
| `nix.settings.builders` | **empty** | **empty** |
| `max-jobs` | 64 | 64 |
| `extra-platforms` | `aarch64-linux i686-linux` | `aarch64-linux i686-linux` |
| `nixbld` processes | 240 | ~3 |
| Doing | aarch64 kernel via `qemu-user` binfmt | one straggler `u-boot` build |

Two conclusions:

1. **Neither host offloads to the other.** `builders` is empty on both, so every
   build is local. The `nix-ssh` authorized key on `s-tau` commented
   `root@s-sigma-remote-builder` is **not** evidence of a working offload — it is
   a key label. `nix-ssh` is a trusted user on `s-tau`
   (`trusted-users = root nix-ssh`, with that key in
   `/etc/ssh/authorized_keys.d/nix-ssh`), and the frequent short
   `nix-daemon --stdio` sessions under `nix-ssh` are `s-sigma` **probing `s-tau`
   as a substituter**, not shipping derivations to it. The target side is wired
   and simply never used for builds.
2. **The idle capacity is real and large.** `s-sigma` is pinned at ~76 load
   while `s-tau` sits ~96% idle with half a terabyte of RAM free. The immediate
   win is not new hardware, it is pointing `s-sigma`'s builds at `s-tau`.

There is also a dead artifact to clean up: `/etc/ssh/authorized_keys.d/` on
`s-tau` holds `nix-ssh.bak-1791317302`, a stale copy of the trusted `nix-ssh`
key. It authorises nothing today, but if anything regenerates
`~nix-ssh/.ssh/authorized_keys` from that directory it would re-authorise a
possibly-rotated key. Delete it.

### `builders` is not a queue

`builders` is parallel *dispatch*, not a persistent queue. If the target is down,
busy beyond `maxJobs`, or lacks a feature, the client silently builds locally.
That is the observed failure mode above: nothing coordinates the two R730s, so
the busy one builds and the idle one waits. Consequences for this plan:

- A builder that is **off** cannot be a `builders` target without clients
  noticing a hang or timeout; it needs `fallback = true` client-side.
- Two independent prebuild timers race (already covered above).
- "Queue a build and walk away" is not expressible; submission must be a
  durable artefact on shared storage.

A real queue is therefore **files on shared storage**, with claim done by atomic
rename. See the NAS constraint below.

### Storage for the store and the cache: CIFS is the blocker, not the NAS

`/mnt/nas/private` is a **CIFS/SMB mount** from `192.168.1.75` (`vers=3.0`,
`sec=ntlmssp`), 18 TiB total, 13 TiB free. Probed directly on `s-tau`: plain file
create OK, hardlink OK, atomic `mv` OK, but `ln -s` returns **`EPERM` /
`Operation not supported`** — at the syscall level, and still failing with the
`mapposix` mount option. It is not a mount-flag problem.

The remote end is a **QNAP Turbo NAS** (confirmed: `:8080` serves `<title>QNAP
Turbo NAS</title>`). Its NFS service is simply **not enabled** — ports 111, 2049
and 20048 are all closed, which is the QNAP default. Enabling it (*Control Panel
→ Network & File Services → NFS Service*, then NFS host access on the share) is a
toggle, and NFS supports symlinks natively. So the constraint below is a
**current configuration, not an inherent property of the NAS**:

| Use on `/mnt/nas/private` | Verdict |
|---|---|
| Nix store or `file://` cache, **over CIFS** | **No** — no symlinks |
| Nix store or `file://` cache, **over NFS** | Technically yes — see the DB caveat |
| Object storage for Attic (Garage/MinIO data dir) | **Yes** — plain files |
| Queue spool `pending`/`running`/`done`/`failed` | **Yes** — atomic `mv` verified |
| Build logs, `flake.lock` stamps, `last-built` markers | **Yes** |

Two reasons to keep the *live* store off the NAS even after enabling NFS:

- **A live store is a SQLite database.** `/nix/var/nix/db/db.sqlite` is exposed to
  partial writes if the NAS or link drops mid-write. With `soft` mounts that is a
  corruption risk; with `hard` it hangs instead. NFS is fine for artifacts, poor
  for a live DB. Give the cache host a local virtio disk.
- **The NAS is itself a VM on the same hypervisor.** Its NIC MAC (`24:5e:be:…`)
  is a QEMU/KVM virtual interface, and `s-tau` is a Proxmox-style host
  (`vmbr0/1/4`, `lxcbr0`). Mounting the QNAP from `s-tau` is not remote storage —
  it is virtualised local storage reached through a network protocol stacked on
  top, adding round-trips to media that is physically right there. `s-tau`'s own
  `/nix` volume (3.7 TiB, 69% used) and `s-sigma`'s `/persist` (2.7 TiB free) are
  both faster for this.

What the NAS is genuinely good for is **durability and independence from the
builders**: surviving a rebuild of `s-sigma`, and holding the `flake.lock` stamps
so an on-demand builder knows what it already did. Those are small-file
workloads with no symlinks, which is exactly its strength. This constrains step
12, not step 13a.

Related: a **shared block device** (iSCSI LUN) is the wrong fix for a *shared*
store — a block device has no cluster coordination, so two hosts mounting the
same filesystem corrupts it. It is fine as a single-mounter disk (e.g. the cache
host's own virtio disk). `iscsi_tcp`/`libiscsi` modules are present on `s-tau`
but no initiator is installed.

### Cache server choice: `nix-serve`, Attic or harmonia

Step 12 currently specifies `services.nix-serve`. That is the smallest possible
thing and is fine, but decide explicitly before implementing, because it changes
what `profiles/nixos/nix/binary-cache.nix` points at:

- **`services.nix-serve`** — no dedup, no GC policy, signing key on the building
  host. Smallest moving part.
- **Attic** (`zhaofengli/attic`) — S3-compatible backend, global dedup, LRU GC,
  and **server-side signing**: "signing is done on-the-fly by the server when
  store paths are fetched; the user pushing store paths does not have access to
  the signing key." That property is the reason to prefer it here: an ephemeral
  builder never holds the cache signing key, so a throwaway on-demand box cannot
  leak what it does not have. Caveat: its README still says "Attic is an early
  prototype."
- **harmonia** (`nix-community/harmonia`) — Rust single binary serving a local
  store directory over HTTP. Fewer parts than Attic, no dedup, no managed
  signing, and needs a real local filesystem (not the CIFS mount).

If near-identical `flake.lock` bumps are the common case, Attic's dedup pays for
itself; if "boring and tiny" wins, keep `nix-serve`. **Whichever is chosen, the
cache host is a cache and never a builder**: no `nix-eval-jobs`, no `builders`
pointing anywhere, sized for RAM and disk rather than cores.

### An on-demand builder that powers itself off (solar case)

Goal: the box powers on, asks "is the fleet closure for the current `flake.lock`
already cached?", works only if not, then powers off. `flake.lock`'s hash *is*
the job identity, so the change question is one file compare and needs no
database.

```bash
#!/usr/bin/env bash
# /etc/nix/prebuild.sh — systemd oneshot, ordered before poweroff.target
set -euo pipefail

PROJ=${PROJ:-fleet}
STATE=/mnt/nas/private/nix-ci
LOCK_HASH=$(sha256sum flake.lock | cut -d' ' -f1)

mkdir -p "$STATE/last-built" "$STATE/logs"

# 1. Cheap early-out: nothing to do, free to shut down immediately.
if [ "$(cat "$STATE/last-built/$PROJ" 2>/dev/null || true)" = "$LOCK_HASH" ]; then
  echo "$PROJ already built for $LOCK_HASH"
  exit 0
fi

# 2. Evaluate. GC roots keep the .drv files alive for the whole run.
nix-eval-jobs --gc-roots-dir /tmp/gc --flake .#hydraJobs \
  | jq -r 'select(.error == null) | .drvPath' > /tmp/jobs

# 3. Build, tolerating individual failures, logging to the NAS.
nix build --keep-going --no-link $(cat /tmp/jobs) \
  2>&1 | tee "$STATE/logs/$PROJ-$(date -u +%Y%m%dT%H%M%SZ).log"

# 4. Record success only if the build actually succeeded.
printf '%s\n' "$LOCK_HASH" > "$STATE/last-built/$PROJ"
```

`nix-eval-jobs` (Hydra's evaluator, extracted: same JSON shape, parallel
evaluation, per-attribute failure isolation, creates a GC root per `.drv`) is
the right tool for step 2. It needs no daemon and no Postgres, so this does not
contradict the "Hydra only as a coordinator" decision above.

Points that are easy to get wrong:

- **Exit before doing the expensive thing.** The early-out is the feature; it is
  what makes "turn it on when the sun shines" cheap on days with no change.
- **Do not power off from inside the build.** A separate unit with
  `After=prebuild.service` decides, so a failed build leaves the box up for
  inspection instead of vanishing.
- **Push results as they complete**, not at the end, so a mid-run power loss does
  not discard hours of work.

### The post-build hook must not block the build loop

Nix's own manual is explicit about the hazard:

> "The post build hook program runs after each executed build, and **blocks the
> build loop**. … A more advanced implementation might pass the store paths to a
> user-supplied **daemon or queue** for processing the store paths outside of the
> build loop."

So the hook only spools, and a long-running uploader on the always-on cache host
drains it:

```sh
#!/bin/sh
# /etc/nix/queue-upload.sh — must return immediately
set -eu; set -f; IFS=' '
mkdir -p /mnt/nas/private/nix-ci/cache-queue/pending
printf '%s\n%s\n' "$DRV_PATH" "$OUT_PATHS" \
  > "$(mktemp /mnt/nas/private/nix-ci/cache-queue/pending/XXXXXX)"
exec true
```

Because the hook touches only the NAS, a slow or absent cache can never stall
builds — the exact failure the manual warns about, and the reason a naive inline
`nix copy` upload hook is wrong here. With Attic this composes cleanly: the
builder pushes unsigned, the cache signs on fetch, and the private key never
leaves the always-on host.

## Target Layout (now largely realized)

The goal is not to make every host list every tiny file, and not to import one
huge bundle everywhere. Use the host root as a readable menu of small named
bundles:

```nix
{
  imports = [
    inputs.lanzaboote.nixosModules.lanzaboote
    inputs.impermanence.nixosModules.impermanence
    inputs.home-manager.nixosModules.home-manager
    inputs.sops-nix.nixosModules.sops

    profiles.nixos.base.default
    profiles.nixos.desktop.i3
    profiles.nixos.virtualization.libvirt
    profiles.nixos.virtualization.podman

    ./hardware
    ./connect-nas
    ./nixos-shell-servers
  ];
}
```

Boundaries:

- `nixos/`: only concrete machines and their local hardware.
- `profiles/nixos/`: reusable system profiles (desktop, server, virtualization
  host, impermanence, pentest, router VM host).
- `profiles/home-manager/`: reusable user profiles.
- `modules/nixos` / `modules/home-manager`: real option-bearing reusable modules.
- `pkgs/`: all local package derivations.
- `overlays/`: only package-set modifications that cannot be a package.
- `library/`: helpers only.

### Convenience Bundles

Convenience bundles are still useful; the mistake is having one catch-all such
as `library/01-general/default.nix`. Prefer role-named bundles:

```nix
profiles.nixos.workstation.full = [
  profiles.nixos.base.default
  profiles.nixos.desktop.i3
  profiles.nixos.virtualization.libvirt
  profiles.nixos.virtualization.podman
  profiles.nixos.packages.workstation
];
```

A host can then import `profiles.nixos.workstation.full`, while `s-sigma`
imports only the subset it needs. If a host imports a bundle, the bundle name
should describe a real role, not just "general".

### Practical Rule Of Thumb

If a host file imports more than roughly 15 tiny shared files, introduce a named
profile. If a profile configures unrelated domains, split it.

Good names describe why a host wants them (`profiles.nixos.base.default`,
`profiles.nixos.desktop.i3`, `profiles.nixos.virtualization.libvirt`,
`profiles.nixos.workstation.pentesting`). Weak names hide intent (`general`,
`common`, `default`, `everything`).

`default.nix` is fine when it means "default for this specific role or
directory", not "all shared config in the repo".

### Use Module Export Sets

Keep populating `modules/nixos/default.nix` and
`modules/home-manager/default.nix` with stable named modules:

```nix
outputs.nixosModules.local-users
outputs.nixosModules.cuda-cache
outputs.homeManagerModules.editors-vscode
```

Hosts can still use relative paths, but exported names make reuse in tests, VMs,
and external flakes easier. Both `modules/nixos` and `modules/home-manager` export
their reusable modules.

## Overlays

### Overlay Policy

Use overlays only for package-set changes that must affect dependency resolution
inside nixpkgs:

- replacing a dependency inside another package;
- carrying a temporary upstream patch;
- exposing an alternate package set such as `pkgs.unstable`.

Do not use overlays for normal local packages. Put those in `pkgs/`.

Add a comment to every non-empty overlay stating what it changes, why it exists,
the upstream issue/PR if any, and the removal condition. `overlays/default.nix`
already aggregates through `additions`, `modifications`, `unstable-packages`,
and the remaining live workaround emits its own runtime warning (`libvirt`
credential overlay), so it needs an explicit removal condition. The `angr` and
`evil-winrm` workarounds were removed: angr 10.0.7
(26.11/unstable) installs but crashes on import against pycparser 3.12
(`TypeError: 'CLexer' object is not callable`) and 9.2.193 (26.05) does not
build, so `angr` is dropped; `evil-winrm` is available from mainline
(`pkgs.evil-winrm`, verified working) and no longer needs the extra tree.

### Unstable Package Set

`pkgs.unstable` is convenient but hides provenance. Standardize access:

- use `pkgs.unstable.<package>` for intentionally unstable packages;
- avoid ad hoc `import inputs.nixpkgs-unstable` in individual modules;
- if a module must choose stable versus unstable, make that explicit in the
  profile or module option.

## Packages

For host features that install a local package and configure system integration,
split package from module:

- derivation in `pkgs/<name>/default.nix`;
- NixOS module in `profiles/nixos/<feature>.nix` or `modules/nixos/<feature>.nix`.

Keep `burp-fix` host-local while it is only `l-envil`-specific `/etc` glue. If
it becomes a reusable wrapper or package, move the derivation into `pkgs/` and
keep the system integration in a profile or module.

## Home Manager

Shared Home Manager logic should live in one place. Either keep recognizable
profiles under `profiles/home-manager`, or under `home-manager/01-general`, but
do not split the shared surface across both without an explicit boundary.

Recommended grouping:

- `profiles/home-manager/base.nix`
- `profiles/home-manager/editors/vscode.nix`
- `profiles/home-manager/desktop-i3/default.nix`
- `profiles/home-manager/git/default.nix`
- `profiles/home-manager/virt-manager.nix`

`profiles/home-manager/` already carries `agents-all`, `claude-code`,
`deepseek`, `desktop`, `desktop-i3`, `desktop-sway`, `mail`, and `nix`. The
`home-manager/01-general` side of the split is the remaining work.

Host-specific user config should become mostly identity, secrets, and imports.

## Host Layout

Keep hardware and machine identity local:

```text
nixos/laptop/l-esp/
  default.nix
  hardware/
  services/
  home.nix
```

Keep reusable service stacks outside host directories unless truly single-host.
For servers, keep role modules explicit:

```text
nixos/server/s-sigma/
  default.nix
  hardware/
  roles/
    vm-host.nix
    nas-mounts.nix
    router-lab-host.nix
```

## Secrets

- Keep host SOPS file selection in the host root.
- Keep user SOPS file selection in the Home Manager root.
- Move repeated age key path conventions into small helper modules if identical
  across hosts.

Do not centralize secret names too early; centralize only repeated mechanics.
Any host rename in the plan above rewrites SOPS keys, so do renames and secret
path changes as one deliberate change, never interleaved with unrelated cleanup.

## VM secret ownership and rekeying (proposal, 2026-12-25)

### Problem

The current split is inconsistent. `s-k3s-sigma` and `s-k3s-tau` already get
their guest SOPS identity injected by the hypervisor from
`secrets/s-sigma-k3s-guests.yaml` / `secrets/s-tau-k3s-guests.yaml`, but most
other guests still have per-guest `.sops.yaml` recipients and/or keys inside a
host-level bundle. Moving a guest to another hypervisor then touches either a
second host bundle or every secret of the guest. The hypervisor is already the
trust boundary for its guests (it can attach to the QEMU console/memory), so
treating it as a second SOPS identity for all guest secrets buys little and
makes rekeying/migration noisy.

### Decision: per-VM bootstrap file, VM-owned secrets

Use one small bootstrap SOPS file per VM, owned by the hypervisor, and keep the
VM's application-secret SOPS file encrypted to the VM's own identity:

- `secrets/vm-<vm>-bootstrap.yaml`
  - Contains only the VM's SSH identity private key (for example
    `id_ed25519`, plus its public key/fingerprints), not application secrets.
  - Encrypted to the hypervisor host key(s) plus operator/recovery keys, never
    to the guest.
  - The hypervisor's pre-start service (`install-<vm>-secrets.service`, ordered
    before `<vm>-vm.service`) decrypts this file and writes the private key
    root-only (`0600`) to the guest's persistent disk path before the VM starts.
    It is idempotent and never logs key material.
- `secrets/<vm>.yaml` (the existing per-VM SOPS file)
  - Contains the VM's actual secrets (application tokens, certificates, cluster
    material, Wi-Fi/AP credentials where applicable).
  - Encrypted to the VM's own SSH public key (age derived via `ssh-to-age`), not
    to the hypervisor.
  - The VM decrypts it itself using the private key injected on disk
    (`sops.age.sshKeyPaths` / `sops.age.keyFile`).

The hypervisor therefore only decrypts the bootstrap key needed to let the VM
unlock its own secrets. It does not need to decrypt or hold the VM's
application-secret file in normal operation.

### Host migration and rekeying

- **Migrating a VM to another hypervisor:** update the recipients of only
  `secrets/vm-<vm>-bootstrap.yaml` (`sops updatekeys`), inject/start the VM on
  the new host, verify, then remove the old host recipient. `secrets/<vm>.yaml`
  and the VM's SSH/app identities stay untouched. During the transition both
  host recipients may be present in the bootstrap rule; do not keep the old one
  after verification.
- **Rotating a VM identity:** generate the new VM private key, put it in the
  per-VM bootstrap file, re-encrypt `secrets/<vm>.yaml` to the new public key,
  deploy/verify the VM, then prune the old bootstrap generation. Use staged
  active/pending/previous generations as with `scripts/rekey ssh`.
- **Rotating a hypervisor key:** re-encrypt only the per-VM bootstrap files
  encrypted to that host; VM application secrets are not rekeyed.
- **SSH user/operator keys:** remain in `ssh-keys/manifest.json` and
  `scripts/rekey ssh` (machines and humans authenticate each other; this is
  separate from VM bootstrap identities).
- **Wi-Fi SSID/PSK material:** belongs in the relevant VM/AP secret files
  encrypted to those VM identities (or a shared guest recipient set), not in a
  hypervisor bundle. `scripts/rekey wifi rotate` refreshes that secret; a host
  migration only re-encrypts the VM bootstrap files.

### Cleanup and implementation steps

1. Replace `secrets/s-sigma-k3s-guests.yaml` and
   `secrets/s-tau-k3s-guests.yaml` with per-VM bootstrap files for
   `s-k3s-sigma` and `s-k3s-tau`; keep `secrets/s-k3s-sigma.yaml` and
   `secrets/s-k3s-tau.yaml` as the VM secrets they unlock.
2. Extract the duplicated seeding logic in `s-sigma/k3s-guest-identity.nix` and
   `s-tau/k3s-guest-identity.nix` into one reusable pre-start module taking
   `guest`, `bootstrapSecret`, destination path, mode and owner.
3. Extend `scripts/rekey` with a `vm` flow (or document the VM bootstrap
   stage/verify/promote/prune sequence) so rotating a VM identity updates only
   that VM's bootstrap and secret recipients. Keep `scripts/rekey ssh` for user
   identities and `scripts/rekey wifi` for the Wi-Fi seed/PSKs.
4. Add checks (and wire them into the pre-commit/pre-push checks):
   - every guest has either a per-VM bootstrap secret or an explicit documented
     exception;
   - no host-level guest bundle remains as the source for a VM identity;
   - the pre-start service works from an empty guest `/persist` and writes the
     key with `0600`/root ownership without logging it;
   - a host migration test re-encrypts only the bootstrap file and proves the
     VM still starts and decrypts its own secret file;
   - `scripts/rekey wifi check` and the SSH identity checks still pass.

### Security boundary

A compromised hypervisor can already read guest memory and attach to its
console; giving it the bootstrap key does not make a compromised guest-host
pair worse. Keep the hypervisor bundle scoped to that host, keep operator keys
separate from host keys, and do not give hypervisor bootstrap secrets to
unrelated guests such as `s-agents`.

## Own Git forge with one-way GitHub mirrors (proposal, 2026-12-27)

### Goal and trust model

Own source hosting is the canonical source of truth; GitHub is an untrusted,
one-way mirror. GitHub must not be in the production deployment, update or
secret path, and no GitHub account, deploy key or CI secret may authorize a
production change. Treat private GitHub repositories as readable by the
provider: do not rely on GitHub privacy for confidentiality, and never mirror
plaintext secrets, keys or client data.

### Target architecture

- Run a small self-hosted forge (Forgejo preferred; Gitea is an alternative and
  is a separate decision) on owned infrastructure, for example a dedicated
  `s-git` VM/container on `s-sigma` or `s-tau`, not on the public Hetzner edge
  and not sharing customer data. Access is private over Nebula/SSH/HTTPS;
  optionally expose an authenticated HTTPS proxy later if external clones are
  needed. Keep a local emergency admin account; SSO through the existing
  identity provider is optional.
- The forge owns repositories, branches, tags, release pins, PR/review state,
  hooks and CI results. Back up the forge database, bare repositories, LFS
  objects, SSH host keys and configuration encrypted and pull-based to the
  NAS/backup host; test a full restore on a clean host.
- A separate mirror-push job/host pushes approved repositories one way from
  the self-hosted forge to GitHub. It holds only a dedicated mirror key/token
  in SOPS, has no production secrets, and never syncs GitHub back to the
  canonical forge. GitHub repositories stay read-only except for the mirror
  identity; branch protection/default branch are configured there, GitHub
  Actions and repository secrets/webhooks are disabled, and human write access
  is removed.
- Mirror policy per repository: decide whether GitHub receives the full repo
  or only a public-safe/scrubbed history. Encrypted SOPS material may be
  mirrored only if the provider seeing ciphertext and metadata is accepted;
  plaintext credentials never are.

### Self-hosted CI runners

Self-hosted runners are part of the target, not an optional follow-up. GitHub
Actions stay disabled on every mirrored repository; CI, checks, releases and
builds run on runners owned and managed by this infrastructure.

- Run runner software (Forgejo Runner, Woodpecker or an equivalent self-hosted
  runner) on owned infra, for example an `s-ci` VM/container on `s-sigma` or
  `s-tau`, separate from the public edge and production customer data. Access
  to the forge/cache is over the private overlay; no inbound public runner
  listener and no dependency on GitHub-hosted runners.
- Pin the runner closure and configuration declaratively (NixOS/profile +
  SOPS registration credentials). Prefer ephemeral/per-job isolated workers
  (container or small VM) so untrusted repository code cannot persist state
  between jobs or reach the host. Nix builds use the fleet binary cache/remote
  builder; cache credentials are job-scoped and short-lived where possible.
- Separate runner classes by trust: for example `pr`/`test` runners for
  untrusted pull-request and `nix flake check`/test jobs, `build` runners for
  artifacts/images, and a separately protected `deploy` runner/label that only
  protected branches or an operator-approved release can invoke. PR/test jobs
  receive no production secrets, SSH keys, deploy keys, SOPS private keys or
  production network routes. Deployment credentials stay on the restricted
  deploy runner/operator path and are released only after branch/review checks.
- Keep runner registration tokens, cache keys and deploy credentials in SOPS
  scoped to the runner/deploy role; never expose them to mirrored GitHub
  repositories, GitHub Actions, or arbitrary pull requests. Logs/artifacts
  must not contain secrets or client payloads and must be retained per policy.
- Mirror repositories may receive reported commit-status/check results through
  a minimal status token, but canonical CI and merge/deploy decisions use the
  self-hosted forge; failure to report to GitHub never blocks canonical work.
- Runner configuration, registration and backup/restore are documented and
  tested (a clean runner can be registered, run checks/builds, and be replaced
  without production credentials).

### Required inventory before migration

1. All Git remotes on laptops, hosts, guests, agents and tenant/tenant-flake
   mirrors; `AGENTS.md`/docs clone instructions.
2. Every GitHub-hosted flake input/ref: host auto-upgrade flake refs, prebuild
   and remote-builder configuration, service/runtime clone URLs, `www`
   checkout source, tenant mirror refs, and `flake.lock` inputs that resolve to
   GitHub.
3. Tokens and deploy keys currently used for source fetch/push: host
   `gh-token`, service-repo deploy keys, runtime-sync deploy keys, git askpass/netrc
   entries and any GitHub Actions repository secrets.
4. CI/automation: GitHub Actions workflows (at least the `www` tests) and any
   webhooks/releases/container images/LFS objects that need migration.
5. Repository owners/maintainers and role/SSO requirements.

### Migration steps

1. Deploy the self-hosted forge and backup/restore test on owned infra; pin its
   package revision and expose it only over the private overlay initially.
2. Import every repository with all refs, branches, tags and LFS objects using
   a bare mirror/clone; push mirror to the self-hosted forge; compare all
   refs/commit SHAs between source and destination and block cutover on any
   difference.
3. Configure default branches (`main`, `staging`, `prod` where applicable),
   branch protection, signed-tag/commit policy and review rules on the forge.
4. Create the one-way mirror from the forge to GitHub with a dedicated bot
   credential; disable GitHub Actions, repository secrets, deploy-key write
   access for humans and inbound webhooks; keep the old GitHub repos as
   temporary read-only mirrors until acceptance.
5. Replace all production fetch/deploy paths with self-hosted private-overlay endpoints and read-only per-host deploy keys: host auto-upgrade,
   builder/prebuild copy paths, `www` checkout, runtime sync, tenant/appliance
   flake mirrors and any admin-app source fetch. Remove GitHub credentials from
   prod and agents except the mirror-push credential on the mirror host.
6. Deploy/register the self-hosted runner classes (`pr`/`test`, `build`, and
   separate protected `deploy` path) without production secrets on untrusted
   jobs; move all GitHub Actions workflows to self-hosted CI or local Nix
   checks and disable GitHub Actions on mirrors. Prove a clean clone,
   `nix flake check`, build and deployment from the self-hosted forge/runners
   with GitHub blocked at the firewall/hosts file. Rotate/revoke old GitHub
   deploy keys and tokens after verification.
7. Mirror third-party flake inputs and container images as well where needed:
   `flake.lock`/nixpkgs/disko/sops-nix and other GitHub-hosted inputs remain a
   GitHub availability/censorship dependency otherwise. `narHash` protects
   content integrity but not availability or metadata; plan own mirrors or a
   verified internal mirror/cache and document exceptions.
8. After a soak period, remove obsolete GitHub deploy keys/tokens and keep
   GitHub as a read-only or manually refreshed mirror with mirror-failure
   alerting. Keep the self-hosted forge backup and restore procedure as the
   recovery source of record.

### Acceptance criteria

- [ ] Canonical repositories and all production deploy/build paths work with
      GitHub unreachable; no deploy key or token outside the mirror host grants
      GitHub write access or production access.
- [ ] Every migrated repo has matching refs/commit SHAs and LFS objects;
      branch protection and default branches are set on the forge.
- [ ] GitHub mirror is one-way, read-only for humans, Actions/secrets/webhooks
      disabled, and mirror failures raise an alert without blocking deployments.
- [ ] Forge backup/restore test succeeds on a clean host; encryption keys and
      restore access are operator-only.
- [ ] Secrets/private content follow the chosen mirror policy; no plaintext
      credentials or client data are mirrored.
- [ ] CI runs on self-hosted runners; GitHub Actions is disabled on mirrors;
      PR/test runners have no production secrets, SSH/deploy keys, SOPS private
      keys or production network routes, and deployment jobs require protected
      branch/operator approval.
- [ ] Runner configuration is declarative, registration/credentials are
      SOPS-scoped, workers are isolated/ephemeral where practical, and a clean
      runner can be rebuilt/registered and run checks/builds without GitHub.
- [ ] No production secret or deployment trigger lives in GitHub.
- [ ] Third-party flake/container/image dependencies have an explicit owned
      mirror or accepted-exception list.

### Open decisions / inputs needed

- Repository list and per-repo mirror policy (full/scrubbed, public/private,
  SOPS ciphertext allowed or not).
- Host/VM location for the forge (`s-git` on `s-sigma`/`s-tau` or another owned
  host), URL/ports, and whether authenticated public HTTPS is required.
- Forge choice (Forgejo/Gitea/other), SSO/user list and emergency admin owner.
- GitHub-side access for creating/retiring mirrors, and confirmation that old
  deploy keys/tokens/Actions may be revoked.
- CI expectations, runner software/host location and isolation model
  (ephemeral container/VM?), runner classes/labels, which jobs may hold
  deploy credentials, and whether GitHub receives read-only commit-status
  reports.
- Backup target/retention/key custody; migration window; third-party
  input/image mirroring scope.

## Boring dynamic infrastructure: NixOS backbone + k3s compute (proposal, 2026-12-27)

### Goal

Make the infrastructure boring and self-checking instead of hand-held: NixOS owns
the immutable host/VM base and networking; k3s owns compute placement and
workloads; one inventory/healthcheck layer makes drift and dead services visible
without burning LLM tokens. This explicitly rejects self-modifying production
or an autonomous agent changing live infra; automation is deterministic,
reversible and reviewed.

### Principles

1. **NixOS is the backbone.** Hosts, VMs, base packages, kernel/network/firewall,
   k3s agent configuration, storage mounts, SOPS access and trust zones remain
   declared in pinned NixOS profiles/flakes. NixOS is not replaced by k3s.
2. **Hardware-bound services stay static; only portable compute is dynamic.**
   Distinguish first:
   - **Hardware-bound (static NixOS role):** physical host/hypervisor, NIC/VLAN/
     public IP, PPPoE/VRF/routing, router, authoritative DNS/DNSSEC, mail/DANE,
     TURN/WebRTC media, storage/NAS/disk/LUKS, GPU/model stores, backup target
     and anything whose identity is a wire, IP or certificate. These stay on
     explicit NixOS host/VM profiles or dedicated edge nodes with declared
     placement; failover is manual or a small paired-node mechanism, never
     generic dynamic scheduling.
   - **Portable compute (k3s):** stateless web/admin/portal apps, workers,
     batch jobs, lab services and other workloads that tolerate being scheduled
     on any eligible node. They use Kubernetes manifests plus node labels,
     taints, resource requests and affinity/anti-affinity; ingress/service load
     balancing stays standard. One host profile + workload manifest/GitOps, not
     a separate flake per website/application.
   - **Stateful workloads:** databases/PVCs on designated nodes/storage classes
     with explicit affinity and backups, never on ephemeral/laptop nodes.
3. **Trust zones are separate.** Prod, pre-prod/testing and lab/ephemeral
   compute are separate clusters/zones with separate secrets, registries,
   networks and authorities. A laptop or test node never joins prod as a
   general worker.
4. **Edge and routing are not normal dynamic workloads.** Public HTTPS/ACME,
   DNS, mail/DANE, TURN/WebRTC media and router/public-IP functions stay on
   approved edge/host-network nodes. A router may be deployed by k3s as a
   pinned hostNetwork workload only after its placement is fixed to named
   capable edge nodes and failover between paired edge nodes is tested; k3s
   must not move the router onto a random node.
5. **No autonomous production changes.** Agents/CI may propose, test and build;
   production promotion has deterministic gates and an operator step. No LLM
   is in the periodic health loop.
6. **Every resource has an owner, healthcheck, backup decision and inventory
   entry.** A change is not done until its check exists and is green.

### Target layers

#### A. Host/VM layer (NixOS)

- Use reusable profiles for host roles: hypervisor, k3s server, k3s agent,
  edge/proxy, DNS/mail/TURN edge, storage/backup, lab, ephemeral compute.
- A host's flake/module describes only its role, hardware, networking and trust
  zone; sites/apps become workload manifests, not new host flakes.
- Keep pinned NixOS closures and rollback generations. Hosts pull/build via the
  internal cache/supply path; production nodes have no arbitrary internet
  egress.

#### B. Compute layer (k3s)

- One small control plane per trust zone (prod, pre-prod/testing, lab/ephemeral;
  do not mix prod and lab in one scheduler).
- Workloads declare resource requests/limits, node labels (for example
  `capability=public-ip`, `capability=gpu`, `capability=turn`, `zone=...`) and
  taints where needed. The standard k3s scheduler picks an eligible online
  node; Services/Ingress provide load balancing.
- Stateful workloads (databases, PVCs, backups) have explicit node/storage
  affinity and are never scheduled on ephemeral/laptop nodes.
- Router/network functions are **static-first**: keep the router on its
  declared NixOS edge node/VM by default. If it is later deployed by k3s, use a
  pinned `hostNetwork` workload with `nodeName`/affinity to named approved edge
  nodes and a small paired failover mechanism (not the generic scheduler); the
  candidate set never includes laptops or ephemeral nodes.

#### C. Inventory and dynamic online nodes

- Maintain one deployment inventory for hosts/VMs/containers/services:
  canonical/legacy name, type, environment, owner, capabilities (CPU/RAM/GPU,
  public IP, storage, edge role), trust zone, healthcheck, backup class and
  secrets scope.
- A small node-labeler/liveness job maps inventory/live facts to k3s node
  labels and cordons offline nodes; native k3s Node status is the first source
  of truth for online/offline. No custom scheduler is needed initially.
- For `l-esp`/laptops, prefer the existing Nix remote-builder/CI batch queue
  for build/cache chunks first; joining k3s as a node adds network and lifecycle
  coupling for little gain. If a measured need remains, an online laptop may
  join only an **ephemeral/lab** cluster as a tainted node
  (`ephemeral=true:NoSchedule`) for stateless batch chunks/tests/build-only
  jobs. It never receives prod secrets, PVCs, router/DNS/mail/TURN workloads or
  customer data; when it disappears, k3s cordons it and reschedules stateless
  jobs.
- Nix cache/build updates remain Nix/remote-builder work (prebuild authority,
  cache/copy timers): when `s-sigma`/`s-tau`/builders are online, schedule
  cache refresh/build jobs there; do not force Nix store maintenance through
  k3s application workloads.

#### D. Monitoring and self-checking (zero-token)

- Deterministic healthchecks on two independent hosts: systemd units, k3s
  nodes/pods, HTTP/TLS expiry, DNS/DNSSEC, mail ports and authentication, TURN
  and media ports, disk, backup freshness, UPS/network/UniFi checks and
  inventory convergence.
- Alerts only on state change; dead-man's switch between monitors; no periodic
  LLM calls. Local model inference is invoked only for triage after an alert.
- Safe restart/watchdog behavior only; no blind reboot or data mutation.
- Every alert links to the inventory entry, runbook and owner.

#### E. Delivery and agent boundary

- Self-hosted forge + one simple runner pipeline (see earlier sections) runs
  diff/supply-chain checks and tests. Production deployment is operator-gated;
  `agent-testing`/`agent-prod-testing`/`agent-prod` remain separate roles.
- Nodes/workloads are compared against the inventory and manifests; drift is
  reported, not silently auto-fixed on prod.

### What is actually smartest (recommended order)

The smartest first move is **not** to build a dynamic scheduler or move
hardware-bound services. It is:

1. Freeze prod and stop new platform experiments.
2. Inventory + zero-token healthchecks + backup/restore proof (highest risk
   reduction per hour).
3. Keep hardware-bound/edge services on explicit NixOS roles and only use k3s
   for workloads that are already portable/stateless; no per-site flakes.
4. Only add dynamic labels/taints/ephemeral compute when a measured workload
   actually needs it; use Nix remote builders/cache timers for build chunks
   before adding laptops to k3s.
5. Keep the router/edge placement explicit and tested; do not make router
   failover a generic Kubernetes scheduling problem.

### What not to do

- Do not build a custom Kubernetes operator/scheduler or self-modifying infra
  before standard labels/taints/affinity fail to solve a measured problem; do
  not force hardware-bound services (router, DNS, mail, TURN, storage, GPU) into
  generic k3s placement.
- Do not move prod databases, DNS, mail, TURN or the router onto laptops or
  ephemeral nodes.
- Do not create a flake per site/workload; do not put customer/prod data on
  shared/test clusters.
- Do not let agents auto-merge/deploy prod or run periodic LLM health checks.
- Do not big-bang rename `s-*` resources; add canonical/legacy inventory first
  and rename by category with aliases.
- Do not scan external/family targets; pentest only allowlisted lab/owned
  replicas, with passive checks or an operator-approved window for prod.

### Phased path

1. **Freeze and inventory:** no big migrations; build resource/healthcheck
   inventory, alias map for `s-*`, back-up/restore checklist and zero-token
   monitor skeleton (including UniFi checks).
2. **Normalize NixOS roles:** extract reusable host profiles; separate system
   configuration from workload manifests; establish stable labels/trust zones.
3. **Split k3s clusters by trust zone:** prod only what is ready; lab/ephemeral
   cluster for `l-esp` and disposable jobs; static node labels/taints first;
   move stateless workloads gradually, stateful only with explicit storage and
   backup rules.
4. **Dynamic placement:** online/offline cordon via native node status,
   ephemeral batch jobs on tainted laptops, Nix cache/build timers on online
   builders; prove prod never schedules onto them.
5. **Router/edge placement:** keep static NixOS placement as default; only test
   a pinned hostNetwork k3s deployment with explicit named edge nodes and a
   tested paired failover if there is a measured reason. Test router loss and
   rollback before any production use; never add laptops/ephemeral nodes.
6. **Health/alert/backup integration:** alerts only on changes, dead-man
   switch, restore tests and runbooks; all services in inventory.
7. **Agent roles and promotion gates:** implement only after the boring base is
   stable and measured; keep prod operator-gated.

### Acceptance criteria

- [ ] Every host/VM/container/service has an inventory entry with healthcheck,
      owner, trust zone and backup decision; `s-*` legacy names map to canonical
      names without a big-bang rename.
- [ ] Zero-token monitors on independent hosts detect a stopped service, dead
      node, expired cert, failed backup, DNS/mail/TURN regression and UniFi
      outage, and alert on state change; dead-man's switch works.
- [ ] Build/cache chunk work uses the existing Nix remote-builder/CI queue; if
      ephemeral laptop compute is added, `l-esp`/laptop nodes only run stateless
      lab/batch jobs when online and are automatically excluded when offline;
      prod secrets/data/router cannot be scheduled there.
- [ ] Prod, pre-prod/testing and lab compute are separate k3s trust zones;
      workloads are scheduled by resource/capability labels with load balancing;
      no per-site flake is required.
- [ ] Hardware-bound router/edge services have explicit static placement and a
      tested rollback/failover path between approved edge nodes; they are never
      scheduled by the generic k3s scheduler or on ephemeral hardware, and edge
      DNS/mail/TURN contracts still pass.
- [ ] A change without a registered healthcheck or without green checks does
      not count as done; prod deploys require operator approval.
- [ ] A restore test and rollback path exist for the core services; no LLM
      token is consumed by the periodic check loop.

### Open decisions / inputs needed

- Which services are hardware-bound/static versus portable/stateless/stateful;
  initial router/edge static placement and paired failover topology.
- Which hosts/VM/laptop classes may join which trust zone and which can be
  ephemeral compute; whether `l-esp` uses only the Nix remote-builder/CI queue
  or also an ephemeral cluster, plus resource limits and GPU/model-chunk policy.
- Where the zero-token monitor and dead-man's switch run; alert destination;
  UniFi recovery/ownership boundary.
- Which existing `s-*` names to canonicalize first versus keep as legacy
  aliases; who owns each inventory entry.
- Backup/restore target and retention; review cadence for periodic updates.

## Three k3s trust-zone clusters, external etcd, portable ingress and private Git (proposal, 2026-12-29)

### Immediate P0: prod k3s is single-server embedded SQLite

Validated against `nix eval .#nixosConfigurations.<host>.config.local.k3s`:

- `s-k3s-sigma-prod`: `role = server`, `datastore = embedded` (single-server
  SQLite). `s-k3s-tau-prod`: `role = agent`, joining
  `https://100.67.0.23:6443`. The production cluster therefore has one
  control-plane failure domain and no second server that can take over.
- The old shared cluster (`s-k3s-sigma` / `s-k3s-tau`) uses `external-etcd`
  with the three-member etcd cluster (`s-delta` + both VMs) and the
  etcd snapshot timer. `profiles/nixos/containers/etcd.nix` currently hardcodes
  those old cluster members, token, secrets and IPs, so it cannot simply be
  reused per environment.
- `local.backup.nasMirror` on `s-sigma`/`s-tau` backs up only the old cluster
  paths and mail; `s-k3s-sigma-prod`/`s-k3s-tau-prod` are not included, and the
  embedded datastore has no snapshot timer. This is a direct P0 before any
  service (including UniFi or a forge) may rely on the prod cluster.

P0 fix: convert the production cluster to `external-etcd` with three members
across failure domains, separate per-environment etcd CA/certs/token/ports/data
directories and SOPS files, snapshots + NAS/offsite backup + tested restore.
Do not put network-critical or stateful operator services on it until this is
green.

### Target topology

- Run **three independent trust-zone clusters**: `prod`, `preprod` and
  `testing` (working names `s-k3s-{sigma,tau}-{prod,preprod,testing}`; the
  operator also used `neon` for the second hypervisor VM name — decide whether
  that is a rename or a new host before implementation). Each cluster gets its
  own two server VMs on the two hypervisors, its own three-member external etcd
  across failure domains, its own Nebula overlay/subnet/lighthouse/ports, own
  k3s token and encryption config, own SOPS files and age recipients, own
  ingress routes/certs and its own backup/restore schedule. No datastore, etcd,
  credentials or trust zone is shared between environments.

- **Three Nebula overlays are a P0, not just a parameterization note.** The
  repo currently has two hardcoded cluster overlays (`nebula-cluster` 100.66.x
  for the old shared cluster and `nebula-prod-cluster` 100.67.x for prod).
  Create/parameterize three isolated overlays (`prod`, `preprod`, `testing`),
  each with its own CA, host certificates, lighthouse endpoints/listen ports,
  subnet and SOPS file/age recipients, and make each cluster's k3s Flannel,
  etcd members and API use only its own overlay. Keep `nebula.mesh` (100.64.x)
  for fleet management/build/Git-mirror traffic. The edge ingress (`s-delta`
  and the same role on `s-gamma`) must reach all three overlays, and no
  environment's overlay may reach another environment's etcd/k3s API except
  through an explicit audited path.

- **Environment domain ownership and ingress routing (verified from SOPS on
  2026-12-29, values not copied here):**
  - `prod` owns the production domain set (`secrets/k3s-cluster-prod.yaml`, key `domains`);
  - `preprod` owns the preprod/staging domain set (`secrets/k3s-cluster-staging.yaml`,
    key `domains`; rename/alias staging to preprod explicitly);
  - `testing` owns the testing domain set (`secrets/k3s-cluster-testing.yaml`, key `domains`);
  - the old shared `secrets/k3s-cluster.yaml` `domains/web` still lists all
    three domains and must be retired/emptied so no domain is served by two
    clusters during migration;
  - `secrets/s-delta-runtime.yaml` `context_edge_routes` currently sends the
    prod domain to the prod ingress but the preprod/testing domains to the
    local old shared-cluster ingress (`127.0.0.1:8080`); after the split each
    domain must
    route to its own environment's ingress over that environment's Nebula
    overlay (and the same route set must work when the edge role runs on
    `s-gamma`). The SOPS route/TLS/ACME/security-txt entries must be updated
    together with the cluster migration, not left pointing at the old cluster
    or a hardcoded control-plane IP.
- **Edge ingress:** `s-delta` is the primary public ingress host, but the same
  NixOS ingress role must be deployable on `s-gamma` (interchangeable /
  active-passive). Decouple the edge ingress from k3s agent membership:
  TLS/ACME/DNS and a per-environment route table live on the edge host and
  forward over Nebula to each cluster's ingress endpoint. Switching
  `s-delta` → `s-gamma` must not require a cluster rejoin; test the switch and
  rollback. Any in-cluster ingress controller is a workload on that cluster's
  own nodes, never pinned to one edge host.
- **Storage:** live state lives in Longhorn PVCs replicated across the two
  cluster servers; the NAS is a backup target, not a live CIFS dependency.
  QNAP NFS is currently disabled — enable NFS or use an equivalent backup path.
  Workloads must not depend on where the NAS sits or which VLAN it is on.
  Per-environment backup/restore: prod/preprod restore-tested, testing
  disposable per URS-84.
- **Network/VLAN profiles:** both hypervisors expose identical VLAN trunks to
  the k3s node VMs; node NixOS normalizes stable per-VLAN interfaces; Multus
  `NetworkAttachmentDefinition`s declare each VLAN profile; workloads select a
  `vlanProfile`, never a host bridge or host-specific IP. Node labels/taints
  identify real capabilities (for example `capability=vlan2`, `capability=unifi`)
  when a VLAN is only wired on one node; per-VLAN firewall/NetworkPolicy keeps
  the cluster from becoming a bridge between VLANs.
- **UniFi / network-adjacent services:** move `s-infra`'s pinned container role
  to a portable appliance profile: either a dedicated VM role that can start on
  either hypervisor with NAS-backed/Longhorn state, or a pinned-capability k3s
  workload with Multus VLAN attachment, fixed address/VIP and Longhorn PVC (no
  generic scheduling). Prove AP inform, STUN/UDP, multicast/broadcast and node
  failover before relying on it. Router forwarding/NAT/DNS/SSH remain
  hardware-bound static roles.
- **Private Git forge and mirrors:** canonical Forgejo runs as an
  operator-controlled service in the prod operator cluster (private
  authenticated ingress over Nebula; NAS-backed storage covered by the 3-2-1
  backup), never customer workloads/data (URS-45/47/55/63). Every standalone
  host (`s-sigma`, `s-tau`, `s-nodus`, `s-gamma`, `s-delta`) and k3s cluster
  keeps a read-only 1:1 mirror synced from the active canonical forge; laptops
  run a local mirror and localhost proxy that prefers the closest reachable
  mirror (home `s-nodus` → edge `s-gamma`/`s-delta` → fleet
  `s-sigma`/`s-tau` → canonical), with GitHub only as a one-way bootstrap
  mirror. Only canonical accepts writes. `system.autoUpgrade`, prebuild and all
  flake inputs use the internal forge/mirror path instead of GitHub; the
  worker/internal-Git endpoint in `secrets/agent-git.yaml` must be provisioned
  (currently empty and fail-closed).
- **Security boundary:** operator clusters hold control-plane/ingress/operator
  services only, no customer code or customer data; customer isolation stays in
  per-client sandbox VMs, LUKS disks, network namespaces and optional per-client
  k3s inside the sandbox. Real production must follow URS-81/82/83/84/85
  (separate real-prod edge/state, offline supply, no public egress, tested
  backups, agent boundary); fake-prod/testing remain disposable.

### Implementation order

1. **P0:** prod `external-etcd` conversion, parameterized etcd profile
   (cluster members/ports/secrets/lighthouse), prod snapshots, NAS backup and
   restore test.
2. Parameterize the k3s/Nebula/SOPS/guest inventory per environment; create
   the three isolated Nebula overlays and `preprod`/`testing` clusters, wire
   the domain→cluster ingress routes (prod domain→prod, preprod domain→preprod,
   testing domain→testing; values only in SOPS), and retire the old shared cluster only after migration
   and restore evidence.
3. Decouple edge ingress from k3s, make `s-gamma` deployable as the same edge
   role as `s-delta`, and test switch/rollback and public TLS/DNS continuity.
4. Longhorn + NAS backup target + VLAN/Multus profiles; move `s-infra`/UniFi
   off the pinned host and prove node/host failover.
5. Canonical Forgejo + mirrors + localhost proxy; switch `autoUpgrade`,
   prebuild and flake inputs away from GitHub; provision the internal Git
   endpoint.

### Open decisions

- `neon` vs `tau` naming for the second hypervisor VM and the `preprod` name.
- Third etcd member placement/capacity per cluster (`s-delta` is a 1 GB VPS;
  three etcd instances may need a dedicated etcd member/host or tighter
  placement).
- Edge ingress failover mechanism (DNS switch vs health-driven proxy/pair),
  and whether `s-delta`/`s-gamma` both stay active or active-passive.
- Enable NFS on the QNAP or choose an alternate encrypted backup target.
- UniFi as portable appliance VM vs pinned-capability k3s workload.
- Canonical forge placement/URL and whether it lives in the prod operator
  cluster or a dedicated internal service; provisioning of
  `secrets/agent-git.yaml` endpoint.

## Profile Boundary Notes From 2026-06-29 Audit

These were noticed while moving GUI applications out of NixOS package sets and
into Home Manager. The unresolved ones remain open work.

- Secure Boot tooling belongs in a boot profile, not core. `sbctl` is owned by
  `profiles/nixos/boot/secure-boot-tools.nix`; do not re-add it to core.
  `pkiBundle` is owned by `profiles/nixos/boot/lanzaboote.nix`.
- Rich Neovim/LSP setup stays an editor profile, not a core dependency. `core`
  is imported by nixos-shell VM host configs, so editor-heavy profiles must
  attach only to interactive hosts that want them. Keep plain `vim` in core
  because nano is disabled and every machine needs a fallback editor.
- Xorg and i3 helper packages stay in desktop/i3 profiles, not core.
- Desktop session plumbing stays NixOS-side (display manager, X11/i3, PAM/i3lock,
  dconf, keyring); browsers, chat clients, PDF readers, RDP clients, LLM GUIs,
  and torrent clients belong in Home Manager.
- NAS/CIFS client glue is a repeated host-local `connect-nas` module. Consider a
  storage/NAS client profile owning `cifs-utils`, mount defaults, and shared
  mechanics while secrets and endpoints stay host-local.
- Host-local VM/nixos-shell support should keep moving toward clearly-named
  profiles; do not mix VM host plumbing, debug packages, network management, and
  persistence disks into a broad host root.
- `profiles/nixos/desktop/packages.nix` still mixes virtualization, desktop
  tools, CLI utilities, and privilege-bearing packages. Split or retire it before
  reusing it on new hosts.

## Staged Cleanup Plan

Rewritten to match the tree as it is. Finished steps are removed rather than
kept as history; what remains is either ordinary remaining work or explicitly
BLOCKED, and each blocked item says why.

### Finished (removed from the plan)

- **Dynamic-import question.** Both remaining call sites
  (`home-manager/l-esp/configs/default.nix`,
  `nixos/laptop/l-esp/optional/default.nix`) now import explicitly. Equality was
  proven by comparing the helper's own resolved list against the explicit one,
  and by evaluating `l-esp` both ways to the same toplevel derivation.
  `library/imports.nix` survives only because `flake.nix` re-exports it as the
  flake's `lib` output — delete it with that line.
- **Window-manager leftovers.** `library/02-window-manager-i3` and
  `library/03-window-manager-sway` are folded into
  `profiles/nixos/desktop/{i3,sway}.nix` and deleted; `l-envil-llm-jail`
  imports the i3 profile. Neutral for every host that already went through the
  profile.
- **Unstable usage.** `pkgs.unstable` is the only sanctioned way to reach the
  set. The two ad-hoc imports are gone and the overlay is documented as the one
  place allowed to `import inputs.nixpkgs-unstable`.
- **Exported module sets.** `modules/nixos/default.nix` exports all five modules
  in its directory; `modules/home-manager/default.nix` exports the reusable Home
  Manager profiles instead of a single name.
- **Stale files.** `overlays/not-workingyet/` is deleted; nothing referenced it.
- **README.** The `build_`/`disabled_` prefix advice is corrected — it stopped
  being true when the scanner was retired — and the README now points at
  AGENTS.md and this file.
- **Option convention.** Decided under "Conventions": new option-bearing
  profiles get `mkEnableOption`; pure aggregators stay aggregators.
- **Memory reclaim policy.** `profiles/nixos/hardware/memory.nix` exists and
  `intel-workstation`, `l-envil`, `l-portal` and `s-nodus` route through it.
- **`01-general` maintenance modules.** `system/autoupdate.nix` and
  `system/garbage-collection.nix` are folded into
  `profiles/nixos/base/maintenance.nix`, which the two jail hosts now import.

- **`library/01-general` split — complete.** `desktop/`, `network/` (including
  the SSID seed data and its derive script), `password-cracking/`, the whole
  `packages/` tree, `impermanence/`, `virtualization-as-host/` and
  `system/{locale,autoupdate,garbage-collection}` + `time/` + `terminals/tmux/`
  now live in their owning profiles. The unreachable leaves and the bundle
  itself are deleted; the directory is gone. Neutrality was checked per slice,
  and for the last batch `l-esp`, `l-envil` and `l-portal` produced byte-identical
  toplevel derivations before and after (evaluated on s-sigma at pinned clean
  revisions with an unchanged `flake.lock`).
- **PR-time check.** `.github/workflows/nix-check.yml` checks formatting and
  parsing of the `.nix` files a change touches and evaluates the flake's host
  discovery and module registries. Full `--all-systems` is documented there as
  not runnable on a hosted runner.
- **Fleet binary cache — server, clients and authority.** The signing key is
  generated once and stored encrypted
  (`secrets/general-binary-cache-signing-key.yaml`), `profiles/nixos/nix/cache-server.nix`
  serves it from s-sigma on `100.64.0.16:5000`, `profiles/nixos/nix/binary-cache.nix`
  is the client subscriber (off until the cache is activated), and
  `profiles/nixos/nix/prebuild-authority.nix` is the single cron authority,
  enabled on s-sigma.
- **Build offload.** s-sigma dispatches to s-tau (`builders.s-tau-builder`,
  `ssh-ng`, `maxJobs = 64`), and the profile's builder fleet is now a real
  definition so a per-builder override no longer discards the rest.

### Remaining: ordinary work

None. The `library/01-general` split is complete (`library/01-general` no longer
exists) and the PR-time check workflow is in place, so everything still open in
this plan is blocked for a reason stated below rather than merely unstarted.

### P2+ issue intake (testing push street)

Actionable items from this file are tracked as non-P0 issues in
`agent-queue/testing-queue.json` (carried on the `testing` branch; see
`docs/nonprod-testing-lane.md`). They never push directly to `main`:

- item 3 formatter gate -> `p2-formatter-gate`
- per-host duplication sweep -> `p2-per-host-duplication-sweep`
- item 6 build distribution activation -> `p2-build-distribution-activation`
- item 7 s-nodus re-activation -> `p2-s-nodus-reactivation`
- router host naming -> `p2-router-host-naming`
- item 8 renderer fleet upstream contract -> `p2-renderer-fleet-upstream-contract`

### Remaining: BLOCKED

3. **Formatter gate — BLOCKED on an owner decision, not on effort.** Making
   `nix fmt` fail on drift means changing `flake.nix`'s `formatter` and adding a
   `checks.<system>.formatting` output. The repo owner has forbidden `flake.nix`
   edits ("keep the flake.nix as small as possible", AGENTS.md) and reverted a
   version of exactly that change. The drift is real and measurable —
   `nixpkgs-fmt --check .` reports 76 of 605 files, none of them under
   `prod-network/` — but it cannot be gated in-tree until that rule changes.

4. **Stale refs / stashes — BLOCKED on permission.** Three stashes exist and
   several stale local branches. Resolving them means deciding what another
   session's uncommitted work was; dropping the wrong one is unrecoverable, and
   one stash sits over protected `prod-network` intent. Needs an explicit
   instruction naming which stash to keep.

5. **Router host naming — BLOCKED and still deliberately not scheduled.** See
   "Host naming (routers)": renaming `s-router-prod` is a deploy-time identity
   change to a live site, needs explicit per-session permission for protected
   paths, and belongs in a from-scratch rebuild with a rollback path.

6. **Build distribution — configured, BLOCKED on activation.** The code side is
   done: the cache server, the client subscriber and the single prebuild
   authority exist as profiles, the signing key is generated once and stored in
   SOPS, and s-sigma offloads to s-tau. What remains is not code:
   `nixos-rebuild` on s-sigma to activate `nix-serve` and the timer, and then
   enabling `local.nix.binaryCache` on the hosts. Subscribing before activation
   would give every host a substituter that times out before falling back to a
   local build. The dedicated `.99` guest is separately BLOCKED on identity: a
   guest needs its own age key (first boot) and a CA-signed nebula certificate,
   both of which need the CA material. Serving from s-sigma uses the identity it
   already has, so the cache could exist without that.

7. **s-nodus re-activation — BLOCKED on deploy and build time.** Generation 72
   still predates `mtk-eth-tso-off`. Confirming it needs a `nixos-rebuild` to
   the board plus an aarch64 closure that is not substitutable; a full
   evaluation alone is hours of emulation. The `|| true` gating asked for here
   is already fixed in `nixos/server/s-nodus/network.nix`.

8. **Renderer fleet — BLOCKED upstream**, exactly as recorded in "Canonical
   realization content is absent" and the sections after it: canonical
   routes/targets and the dropped equal-cost-multipath member set must come from
   the producer before any renderer can consume them without inventing meaning.

   A second, independent blocker surfaced while fixing CI: evaluating one
   router VM's configuration costs ~21 GiB of RSS, which no hosted runner has.
   Measured on s-sigma (503 GiB), forcing a single trivial attribute:

     s-infra.config.networking.hostName            1 081 MiB   (normal guest)
     s-router-clab.config.networking.hostName        1 236 MiB
     s-router-nixos.config.networking.hostName       1 443 MiB
     s-router-prod...toplevel                          7 707 MiB
     s-router-cobalt.config.networking.hostName     18 538 MiB
     s-router-neon-new.config.networking.hostName   20 891 MiB

   The cost is in instantiating the rendered configuration, not in any one
   attribute: asking for `networking.hostName` and asking for an (empty)
   `networking.nftables.ruleset` both cost ~21 GiB. So `nix derivation show
   .#nixosConfigurations.s-router-neon-new...toplevel` dies on a 16 GiB GitHub
   runner with `error: arena ran out of space`, and it dies for the nightly
   per-host check too. This is a renderer-size problem, not a CI-tuning problem,
   and it cannot be fixed from this repo.

## Validation Strategy

For every cleanup step:

- Run `nix flake check --all-systems` when the build cost is acceptable.
- At minimum, run targeted evals:

```sh
nix eval .#nixosConfigurations.l-esp.config.system.build.toplevel.drvPath
nix eval .#nixosConfigurations.l-envil.config.system.build.toplevel.drvPath
nix eval .#nixosConfigurations.s-sigma.config.system.build.toplevel.drvPath
```

- For package changes, build the affected package directly.
- For Home Manager-only moves, eval the affected user config before rebuilding
  the host.

For the memory profile (step 14), the config eval proves nothing. Validate on
the host after activation:

```sh
# order-6 blocks must be non-zero after a day of normal use
tr -s ' ' < /proc/buddyinfo | grep Normal
dmesg | grep -c 'Tx queue alloc failed'          # expect 0, was 458
journalctl -b -k | grep -c 'page allocation failure'   # expect 0, was 313
grep -E 'SReclaimable|SUnreclaim' /proc/meminfo
grep -E 'compact_|allocstall' /proc/vmstat
```

For s-nodus (step 15), the config eval is not enough either — the whole finding
was that HEAD and the running system disagreed:

```sh
systemctl status mtk-eth-tso-off --no-pager | head -3   # must be active
sudo ethtool -k eth1 | grep -E 'tcp-segmentation-offload'  # must be off
readlink /run/current-system                             # must be the new drv
vmstat 1 5                                               # gu/sy after CPU policy
cat /proc/pressure/cpu
```

Concurrent `nix eval` runs contend on one eval cache and may emit an occasional
SQLite "database is busy" warning; that is benign.

## What Not To Do Yet

- Do not rename host directories while host discovery depends on direct
  subdirectories — except as the single, gated change in step 11.
- Do not rename `s-router-prod`. It is the live neon-site router; the naming
  inconsistency is documented here on purpose so it can be fixed at the next
  from-scratch rebuild, not against a running site.
- Do not convert everything into option-bearing modules at once.
- Do not move secrets during the import cleanup.
- Do not combine unrelated cleanup with package updates.
- Do not touch `prod-network/{prod,testing,current}/` without explicit,
  per-session permission naming the exact files.
- Do not re-add `library/01-general/default.nix`. It is retired and deleted;
  a new host that needs much of it wants a `profiles.*` bundle instead.
- Do not leave a mixed commit that "also adds" or "also removes" a probe host
  stub alongside unrelated fixes; that pattern has silently undone deliberate
  removals twice.
- Do not "fix" wifi `Tx queue alloc failed` by changing `iwlwifi` module
  parameters before checking `/proc/buddyinfo`. The failure is memory
  fragmentation (see "Memory reclaim policy is absent" above); touching the
  driver hides the symptom and leaves the real leak in place.
- Do not set `vm.watermark_boost_factor` upward on hosts with `iwlwifi`. It
  already fires and fails there.
- Do not trust a comment in a host file as evidence a mitigation is active.
  `s-nodus/network.nix` declares the MT7988 TSO/GSO guard and it was absent from
  the running system for a month (`systemctl status mtk-eth-tso-off` -> not
  found, `ethtool -k eth1` -> `tx-tcp-segmentation: on`). Verify against
  `/run/current-system`, not against git.
- Do not convert the tree to the dendritic pattern (see "The dendritic pattern:
  not used here") as a cleanup step, and never alongside another fix. It
  re-sorts import order, which is what the `mkForce`/`lib.mkAfter`
  bridge-and-renderer overrides on `s-nodus` currently rely on; a wrong winner
  there takes a site's client L2 (and its Wi-Fi) down. If it is ever wanted, it
  is a from-scratch rebuild of one disposable host first, with the effective
  config diffed before and after.
- Do not size `zramSwap.memoryPercent` as a fraction of *total* RAM on a host
  that also hosts a fixed-size VM. s-nodus runs a 2048 MiB guest on 3.8 GiB and
  sizes zram at 100%; `/sys/block/zram0/mem_limit` does not exist on that
  kernel, so there is no ceiling.

## Desired End State

The repo should make these questions easy to answer:

- Which machines exist?
- Which profiles does each machine use?
- Which packages are local to this flake?
- Which overlays are active, and why?
- Which modules are reusable outside this repo?
- Which files are host-specific hardware or secrets glue?

The remaining open items are the BLOCKED entries in the Staged Cleanup Plan.

## Canonical realization content is absent: the renderer fleet is BLOCKED on an upstream contract

Recorded 2026-11-21 while bringing the containerlab renderer's test suite into the
HAT. This is the single architectural item that keeps the renderer fleet from
being "a small shim around the realization schema", and it cannot be fixed
inside a renderer.

### What is proven

- `network-renderer-containerlab-linux-backend` CI run 44933503740 is **red** on
  exactly one test, `tests/test-raw-cpm-consumption.sh`:
  `FAIL RR_RAW_CPM_INPUT`, hits `host-module.nix:control_plane_model`,
  `flake.nix:control_plane_model`, `flake.nix:controlPlaneEnvelope`.
- `network-realization-model`'s `canonical-bundle-content` check is red by
  design, and states the consequence: a renderer that needs canonical content
  fails loudly (`network-renderer-openconfig`, no `canonicalInterfaces`), while
  the ones that read the plain CPM keep passing and cannot see that the
  canonical field is missing.

### Why this is BLOCKED rather than pending work

Three facts pin it, each measured, not inferred:

1. **The model forbids carrying canonical content.**
   `network-realization-model/src/default.nix` asserts, as an invariant:
   `candidate.network.data == cpm`, failing with
   `NR_REALIZATION_INVENTED_SEMANTIC` otherwise. Emitting
   `canonicalInterfaces` therefore trips the model's own invariant until that
   identity rule is replaced.
2. **The schema defines no canonical network shape.**
   `network-realization-schema` fixes the bundle envelope (`kind`, `revision`,
   required keys) and nothing else: `grep -r canonicalInterface` over it returns
   no hits. There is no contract for a renderer to consume.
3. **Coverage is single-rule.** `canonicalRecordsFor` maps `network.data` leaf
   for leaf with `transformationRule = "cpm-identity-v1"`, and the coverage
   invariants reject any other rule. Canonical objects would need their own rule
   *and* their own coverage rows for every leaf they add.

So the fix is a spec-first, three-repository contract change (schema shape →
model emission and coverage rule → renderer consumption), plus the GAMP chain
(FS-310 governs it). It must not be done from inside
one renderer, and it must not be made green by adding the hits to the test's
allowlist — the test says so explicitly, and doing it would leave the fleet
"consuming the CPM with a validation wrapper around it".

### What must not be done instead

- Do not allowlist the containerlab hits. The test's own text forbids it; the
  allowlist is for deliberate, documented exceptions and there is no canonical
  content to switch to yet.
- Do not have a renderer derive interfaces from the raw CPM to silence the scan.
  That is the invention FS-310 and SMS-100 forbid, and the goal of the whole
  exercise.

### Consequence for acceptance

The HAT client result (both sites, both families, cross-tenant Tang) does not
depend on this item and passes today. The containerlab renderer's *correct
consumption* criterion does, and stays red until the contract above is changed.

### Evidence (verbatim, 2026-11-21)

`network-renderer-containerlab-linux-backend` CI run 44933503740,
`tests/test-raw-cpm-consumption.sh` (exit 1):

```
FAIL RR_RAW_CPM_INPUT: this renderer takes network semantics from the plain control-plane model.

  hits:
    host-module.nix:control_plane_model
    flake.nix:control_plane_model
    flake.nix:controlPlaneEnvelope

  `controlPlaneEnvelope` is the producer's CPM, returned by
  canonical.validateInput unchanged. `control_plane_model` is the same value
  under its own name. Reading either is not consuming the canonical bundle:
  it is consuming the CPM with a validation wrapper around it.
```

`network-realization-model`, check `canonical-bundle-content`:

```
FAIL canonical-bundle-content: the realized bundle carries no canonical network content.
  bundle.network.data is the producer's CPM data unchanged (sites,
  secret projections, version). It has no canonicalInterfaces, no
  canonical routes, no canonical anything.
```

The two violations that pin the blocker:

```
src/default.nix:      _network =
                        if candidate.network.data == cpm then true
                        else fail "NR_REALIZATION_INVENTED_SEMANTIC" "/network/data"

src/default.nix:      coverageInvariants = {
                        classification = "realized";
                        transformationRule = "cpm-identity-v1";
                      };
```

`network-realization-schema`: `grep -rn canonicalInterface .` -> no matches.
The schema fixes `kind`, `revision` and the required top-level keys only.

Note on the scan's other two hits: `flake.nix` contains a negative fixture
(`rawRejected`) that builds a bare CPM to prove it is rejected, and an assertion
(`accepted.controlPlaneEnvelope.control_plane_model == bundle.network.data`)
that records this very gap. Neither is a read of semantics, but only
`host-module.nix:181` is an actual consumption site; the gate cannot pass while
that one exists, because there is no canonical content to switch it to.

### Progress since the first record, and the part that is still BLOCKED

`network-control-plane-model` 8568ab6 now:

- publishes `canonicalInterfaces` (target-qualified identity, IANA ifType,
  `enabled`, canonical path), so a renderer can map modelled interface identity
  instead of deriving it from a platform interface name; and
- fixes the exit-route defect: a core's egress-only provider overlay and its
  fabric p2p handoff no longer install competing defaults into the one shared
  policy table. Measured before: `table 1003 0.0.0.0/0 metric 50 claimed by
  overlay-wg-egress, p2p-core-nebula-upstream-selector`. The exit owns the
  default; the handoff carries reachability to it. That is the mechanism of the
  2026-11-21 live cobalt IPv6 exit failure.

`network-renderer-containerlab-linux-backend` (and the other four renderers) are
still BLOCKED on the rest of the contract: they read network semantics — routes,
interfaces, targets — from `network.data`/`controlPlaneEnvelope`, which is the
CPM with a validation wrapper. Publishing `canonicalInterfaces` removes one
class of read; it does not canonicalize routes, targets or policy, and until
those exist in the bundle a renderer cannot consume them without inventing.
The open gate is `tests/test-raw-cpm-consumption.sh` (RR_RAW_CPM_INPUT).

No allowlist was added to that test and no renderer was taught to reconstruct
meaning from the raw CPM.

### Verified CI state after the pin advance (2026-11-21)

- `network-control-plane-model` 8568ab6: CI run 44947343820 `success`
  (job `test suite` green; full local suite 274 PASS / 0 FAIL).
- `network-site-esp` 8b6b45f: client HAT passes on both sites, both families,
  `tang6` returns a signed payload.
- Still red by design, and left red: `network-renderer-{nixos,nebula,wireguard,
  containerlab-linux-backend,access-endpoint-nixos}` `test-raw-cpm-consumption.sh`
  and `network-realization-model` `canonical-bundle-content`.

The gate is not silenced: no allowlist entry was added, and the fix is the
contract change described above (canonical routes/targets/policy in the bundle),
not a renderer-side reconstruction.

### The renderer gate is mis-specified as well as unmet

While removing a genuinely dead producer read from
`network-renderer-nixos` (`s88/ControlModule/lookup/render-inputs.nix`, commit
324eeffb), the RR_RAW_CPM_INPUT scan showed what it actually matches in a current
tree: `s88/ControlModule/api/debug-payload.nix` reports six hits, of which ONE is
a read (`controlPlaneOut.control_plane_model.data`) and five are provenance
strings such as

    source = "controlPlaneOut.control_plane_model.data.*.trafficPathValidation.validPaths";

Those strings record where a rendered value came from. A scan that counts them
cannot be satisfied by an honest renderer: passing it requires deleting the
provenance it is supposed to preserve. So the gate needs a decision -- match code
reads only (strip comments and string literals), or accept that provenance
strings are not consumption -- before any renderer can pass it honestly.

This is recorded as BLOCKED rather than patched, because changing the matcher to
make the five strings stop counting is the same "adjust the test" move that was
reverted for the S88 audit: the finding must be decided by the owner, not by
whoever wants a green run.

### Fleet hygiene fix landed; renderer gate still BLOCKED

- `network-labs` 34071ccd: the no-private-reference guard now forbids BOTH
  private repository names (it only knew one, which is how the private site
  harness was named in a public GAMP document), and the document describes the
  harness instead of naming it. CI 44949737196 success.
- `network-renderer-nixos` 324eeffb: removed an inventory fallback that read the
  producer artifact but could never fire (no producer emits that member). The
  RR_RAW_CPM_INPUT gate is still red for a genuine read, and for provenance
  strings it counts as reads — pending the owner's decision recorded above.

### Per-relation policy routes share one table: the renderer gate's real cause

Measured on `single-wan` (control-plane model, `access-admin` p2p interface):

    dst 10.20.10.0/24  via 10.10.0.1  tableId null  metric null  relationId null
    dst 10.20.10.0/24  via 10.10.0.1  tableId null  metric 40    relationId null
    dst 10.20.10.0/24  via 10.10.0.1  tableId null  metric null  relationId null

and the tenant interface carries `10.20.15.0/24` twice. The containerlab
renderer reports these as one authority with several next hops and refuses the
site (`FS-310: conflicting-next-hop`), which is why five
renderer repos are red.

Attempted fix, and why it is wrong: dedupe the emitted tuple
(destination, next hop, table, metric). It looks right — two identical
`ip route replace` commands — but it removes routes the model requires:
`FS-370` then fails with "policy/DS per-lane
return-path missing". So those routes ARE distinct selection authorities that
`routeKey` keeps on purpose (relation identity), and the defect is one layer
down: each relation's route is emitted with `tableId: null`, so several
authorities share one policy table and collapse into one command.

The fix therefore belongs in the table/lane assignment: a per-relation policy
route must carry its own table (or an explicit multipath member set), which is
FS-315's "each selection authority carries its own policy table or lane
relation". That is a producer-side modelling change, and it needs the spec item
to say which relation gets which table before it can be implemented.

Reverted; the control-plane model is back to 274 PASS / 0 FAIL.

### The modelled multipath behaviour is dropped between intent and renderer

The `single-wan` conflicts are not missing data — the model *declares* multipath
and nothing downstream carries it:

- intent vocab: `network-labs/examples`
  declares `behaviors = [ "equal-cost-multipath" ]` with `selects = [...]`, and
  says outright that "the concurrent equal-cost behavior is declared, not
  inferred from the member count".
- forwarding model: `implementation/lib/routing/site-routing.nix` consumes the
  behaviours list but only asks whether `"bgp"` is present; a site whose only
  behaviour is equal-cost-multipath runs the base static scheme and the
  declaration is discarded.
- control-plane model: `grep -rn equal-cost-multipath src` returns nothing.
- renderer: `clabgen/s88/CM/linux_routes.py` has
  `_has_explicit_multipath_authority(...)` returning `False`, documented as
  "Currently no multipath authority mechanism exists; this is a construction stub
  that returns False until the upstream contract is implemented."

So the chain is: declared in intent -> normalized into node behaviours -> dropped
at the forwarding model -> never emitted by the CPM -> renderer stubs it out and
rejects the site with `conflicting-next-hop`.

The fix is the contract FS-315 already implies ("one route-selection authority
shall have one modeled semantic next-hop set ... unless explicit multipath policy
names the complete authorized member set"): the CPM must emit that member set
from the declared behaviour, and the renderer must consume it instead of returning
False. It cannot be inferred from route multiplicity — the intent explicitly
forbids inferring it from the member count.

### Renderer state after the CPM 48a63ae advance (verified via CI)

Reduced to one gate in four of the five renderers:

| repo | remaining failure |
|---|---|
| network-renderer-containerlab-linux-backend | `test-raw-cpm-consumption.sh` (RR_RAW_CPM_INPUT) |
| network-renderer-nebula | `test-raw-cpm-consumption.sh` (RR_RAW_CPM_INPUT) |
| network-renderer-wireguard | `test-raw-cpm-consumption.sh` (RR_RAW_CPM_INPUT) |
| network-renderer-access-endpoint-nixos | `test-raw-cpm-consumption.sh` (RR_RAW_CPM_INPUT) |
| network-renderer-nixos | SMS-060, SMS-020, RR_RAW_CPM_INPUT |

Fixed and pushed this round:

- containerlab `220c5bb`: the per-node `exec` list now carries one route per
  (family, table, destination). The dedupe has to happen at the emitted topology
  (`render_topology`), because the two writers are different modules and the
  duplicates only coexist in the final exec list; it is token-based because the
  list quotes `sh -c` payloads as `'"'"'` and `re.compile` trips the
  dynamic-code guard (FS-310).
- containerlab `86c57aa`: removed interface-name literals I had introduced in
  docstrings (SMS-040 forbids them) — my own regression, confirmed against a
  worktree at HEAD.
- wireguard `de5916d`: two peers claiming one prefix on one interface is
  refused with the SMS-022 diagnostic (it previously emitted both).

Attempted and reverted in `network-renderer-nixos` (kept as history, reverted in
`991048f4`): a cross-interface dedupe of `(family, table, destination, metric)`.
It fixed SMS-060 (`537 rendered policy routes across 8 container(s) … no
duplicated occurrence`) but broke three tests that pass at HEAD —
`FS-540-…-SMS-040`, `test-transit-endpoint-return-routes`,
`test-upstream-selector-core-main-routes` — because identical prefixes on several
interfaces are legitimate for transit and upstream paths. A narrower variant
(only drop a route whose `Table` differs from the interface's own allocation)
keeps SMS-060 green and transit green but breaks the same two, so the
discriminator is not the table alone; it is the lane relation the canonical
record names.

### The nixos renderer duplicate is a multipath choice, not a duplicate

Two more predicates were measured on `network-renderer-nixos` SMS-060 and both
are wrong, so both were reverted:

1. Drop a route whose `Table` differs from the owning interface's allocation.
   SMS-060 PASS and transit PASS; `FS-540-…-SMS-040` and
   `test-upstream-selector-core-main-routes` FAIL. Those tests need a route
   materialized into a table the interface does not itself allocate.
2. Drop a route that is an exact duplicate including `Gateway`. SMS-040 PASS,
   upstream PASS, transit FAIL, SMS-060 FAIL.

Together they settle what the SMS-060 duplicate is: the two primitives carry
**different next hops** for one (family, table, destination) — a multipath
choice, not a repeated record. A renderer may not pick a member, and the model
does not name one (the declared `equal-cost-multipath` behaviour is dropped by
`network-forwarding-model/site-routing.nix`, which reads only `bgp`). So the fix
belongs upstream: emit the member set for the declared behaviour, or select one
member per (prefix, lane) — the same contract item recorded earlier.

Renderer gates remaining: `RR_RAW_CPM_INPUT` in five repos, plus this SMS-060 and
SMS-020 in `network-renderer-nixos`.

BLOCKED: the remaining renderer gates need the upstream multipath member set
(the declared `equal-cost-multipath` behaviour is dropped by
`network-forwarding-model/site-routing.nix`) and canonical routes/targets for
`RR_RAW_CPM_INPUT`. Neither can be decided in a renderer.

### network-renderer-openconfig is green (2026-11-22)

`5eb5c1a` advanced two inputs and the suite passes, including
`PASS FS-310 (10 canonical interface(s) published for 5
runtime target(s))`:

- network-control-plane-model `7f33773` -> `48a63ae` (publishes
  `canonicalInterfaces`; the old pin produced "carries 5 runtime target(s) but
  publishes no canonicalInterfaces");
- network-labs `b3c5b4e` -> `34071ccd` (the pinned FS-230 fixture predates
  the FS-322 scope migration and still carried `from.uplinks`, rejected by
  network-compiler/lib/correctness/policy/external-selector.nix as
  E_SUPERSEDED_CONTRACT).

Remaining red: containerlab, nebula, wireguard, access-endpoint (each only
RR_RAW_CPM_INPUT) and the nixos renderer (that plus SMS-060/SMS-020). All of them
need canonical routes/targets in the bundle, and the nixos SMS-060 additionally
needs the multipath member set that the forwarding model never emits. BLOCKED on
that upstream contract; no renderer-side workaround has been kept.

### Canonical surface complete for the renderer fleet (2026-11-22)

`network-control-plane-model` now publishes, beside each other and all CI-green:

| key | what it carries | consumer proven |
|---|---|---|
| `canonicalInterfaces` | target-qualified interface identity + IANA ifType | openconfig (green, 5eb5c1a) |
| `canonicalRoutes` | target, interface, runtimeIfName, sourceKind, policyOnly, family, dst, gateway, tableId, metric, kind, deploymentHost | containerlab (green, d9b166b) |
| `canonicalWireGuard` | providers + providerContracts.wireguard | wireguard (green, fc2cdcd) |
| `canonicalSites` | overlay facts per site, incl. each overlay's complete record (`facts`) | wireguard |
| `canonicalRuntimeTargets` | enterprise, site, target, role, placementHost, logicalNode, containers | nebula (next) |

Each is a projection of the producer's own values, so none can disagree with the
model it came from. The pattern that has worked three times: publish the slice,
consume it in the renderer, and the RR_RAW_CPM_INPUT gate passes without being
loosened.

Remaining: nebula (consume canonicalSites + canonicalRuntimeTargets, migrate its
ten fixtures), access-endpoint (needs its own slice), nixos renderer (SMS-060
multipath member set; SMS-020 fails identically at HEAD).

### Renderer canonicalization: what worked, and the two traps (2026-11-22)

Three renderers are now green on canonical content, each verified by CI:

| renderer | commit | consumes |
|---|---|---|
| network-renderer-openconfig | 5eb5c1a | `canonicalInterfaces` |
| network-renderer-containerlab-linux-backend | d9b166b / 3bc12db | `canonicalRoutes` |
| network-renderer-wireguard | fc2cdcd | `canonicalSites` + `canonicalWireGuard` |

Production side, all CI-green in network-control-plane-model: `canonicalInterfaces`,
`canonicalRoutes` (6e56f39, 38103bb), `canonicalWireGuard` (d77d073 + 847af4e),
`canonicalSites` incl. per-overlay `facts` (c016c19, bbb7782),
`canonicalRuntimeTargets` incl. realized `interfaces` (02099bd, f6c35c7).

Two traps, both measured, that explain why the remaining three renderers keep
failing at their fixtures rather than at their source:

1. **`compileAndBuildFromPaths` short-circuits.** When the input is a
   renderer-input payload it returns `rendererInputPassThrough`, so the canonical
   keys are never added. Measured on FS-540's `intent-test-clients.nix`:
   `control_plane_model` keys are `[data, deployment, meta, realization, render]`
   -- no `canonical*`. A renderer cannot consume canonical collections from such
   a fixture no matter what the producer publishes.

2. **A projection must be shape-defensive.** Flattening
   `data.<ent>.<site>.endpointAssignment` in an assembly helper broke 48 of 274
   CPM tests, because fixtures carry arbitrary site shapes. Reverted.

Remaining, per renderer:

- **nebula**: needs the canonical site model in full (its plan reads
  node-level `dynamicFirewallCidrs` / `unsafeRoutes`, overlay runtime nodes);
  small slices are provably insufficient after four attempts.
- **access-endpoint**: needs endpoint assignments published from the build that
  produced the model (not a pass-through payload), and its fixtures moved from
  `.data.<ent>.<site>.endpointAssignment` to the artifact-level
  `endpointAssignment`. FS-720's check 1c only requires
  the source to consume endpoint assignments, so this is not a spec conflict.
- **nixos renderer**: `canonicalRoutes` is available; SMS-060 needs the multipath
  member set that `network-forwarding-model/.../site-routing.nix` drops (it reads
  `behaviors` only for `bgp`), and SMS-020 fails identically at HEAD.

### Final state of the renderer canonicalization (2026-11-22, end of session)

Green, each verified by CI after consuming canonical content (no gate loosened):

| renderer | commit | consumes |
|---|---|---|
| network-renderer-openconfig | 5eb5c1a | canonicalInterfaces |
| network-renderer-containerlab-linux-backend | d9b166b / 3bc12db | canonicalRoutes |
| network-renderer-wireguard | fc2cdcd | canonicalSites + canonicalWireGuard |

Producer (`network-control-plane-model`, 274 PASS / 0 FAIL throughout):
canonicalInterfaces, canonicalRoutes, canonicalWireGuard, canonicalSites (each
entry carries the overlay's complete record in `facts`), canonicalRuntimeTargets
(each entry carries the target's complete record in `facts`), all built on BOTH
assembly paths after 6591f72.

Three renderers remain red, and the reason is now precise for each:

- **nebula** -- five attempts. Even with every canonical collection and full
  `facts` published, and with fixtures adapted, its plan still resolves
  `plan.nodes` from site-level structure that the canonical collections do not
  express. Fixing it needs either a designed canonical *site* record (not a
  rename of the model) or rewriting the plan to iterate
  `canonicalRuntimeTargets` directly. Both are renderer design work.
- **access-endpoint** -- needs endpoint assignments published from the building
  assembly plus four fixtures moved to artifact-level `endpointAssignment`;
  FS-720's check 1c is an OR over names, so this is not a spec conflict.
- **nixos renderer** -- needs the multipath member set that
  network-forwarding-model/.../site-routing.nix drops (it reads `behaviors` only
  for `bgp`); SMS-020 fails identically at HEAD.

BLOCKED on renderer design decisions (nebula) and on porting fixture inputs in
the same commits as the source changes (access-endpoint), plus the multipath
member set (nixos renderer). No gate was loosened and no renderer was taught to
invent meaning at any point in this session.
