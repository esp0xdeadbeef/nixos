TLDR this repo was never ment to be public, but someone wanted it so i published it.

# this nixos config is based on the configuration of Misterio77's config

https://github.com/Misterio77/nix-starter-configs


# Import convention

Hosts import explicit profiles and host-local modules by intent. `imports` is
never regenerated from whatever `.nix` files happen to be in a directory.

This used to be optional: `library/imports.nix` provided directory-scanning
helpers (`enabledImports`, `enabledImportsRecursive`) that two call sites still
used, so a module could be active without appearing in any `imports` list. Those
call sites are migrated and nothing in the tree uses the helpers any more. The
file survives only because `flake.nix` re-exports it as the flake's `lib`
output.

Consequences worth knowing:

- Adding a file does nothing until it is listed. That is the point: the list is
  the source of truth and can be read without also knowing which scanner
  touched it.
- Disabling a module is a deletion, or commenting out its line. The old
  `build_` / `disabled_` filename prefixes no longer *do* anything -- nothing
  scans for them. Directories still carrying those names
  (`home-manager/l-esp/configs/build_osep/`,
  `nixos/laptop/l-esp/optional/build_*/`) are simply not imported.

Two places are the registry for shared config, rather than paths a host should
learn:

- `profiles/default.nix` names every NixOS and Home Manager profile.
- `modules/nixos/default.nix` and `modules/home-manager/default.nix` export the
  reusable modules as `outputs.nixosModules.*` / `outputs.homeManagerModules.*`
  for tests, VMs and external flakes.

# Where the work is tracked

- `AGENTS.md` -- the conventions that apply to changes here (formatter, commit
  format, protected paths, the network-layer rules).
- `improvement.md` -- the open work: structural cleanups, the memory-reclaim
  policy, build/cache design, and the items explicitly deferred or blocked.

`flake.nix` is deliberately kept as small as it can be: it discovers hosts and
wires inputs. New behavior belongs in a `default.nix` module or a named profile,
not in the flake.

# Physical hardware

Only machines that own their hardware are listed. Every other entry in
`lib.hosts` is a `nixos-shell` guest: a QEMU VM started under tmux on one of the
hosts below (`/run/nixos-shell/<host>.tmux`), so it shares that host's CPU, RAM
and disk and has no hardware of its own to document.

Addresses are `nebula.mesh` (`100.64.0.0/24`).

| host | form | CPU | RAM (installed) | storage | GPU |
|---|---|---|---|---|---|
| `l-esp` (.10) | HP ZBook Fury 16 G9 | i7-12850HX, 16C/24T | 32 GiB (30.9 usable) | 4 TB Samsung 990 PRO NVMe | UHD 770 + RTX A1000 |
| `l-envil` (.13) | Dell XPS 17 9730 | i9-13900H, 14C/20T | 64 GiB (2x 32 GiB DDR5, 61.8 usable) | 4 TB Samsung 990 PRO + 1 TB SK hynix PC801 | Iris Xe + RTX 4070 Max-Q |
| `l-portal-unstable` (.14) | Lenovo 21BYS03Y00, aarch64 | 4x Cortex-X1C + 4x Cortex-A78C, 8C/8T | 16 GiB (15.0 usable) | 512 GB Micron MTFDKCD512TFK | none |
| `s-sigma` (.16) | Dell PowerEdge R730 | 2x Xeon E5-2698 v3, 32C/64T | 512 GiB (16x 32 GiB ECC, 503.7 usable) | 4 TB SPCC NVMe (+ 8 GB IDSDM) | Matrox G200eR2 |
| `s-tau` (.17) | Dell PowerEdge R730 | 2x Xeon E5-2698 v3, 32C/64T | 512 GiB (16x 32 GiB ECC, 503.7 usable) | 2x 2 TB Samsung 980 PRO, mdraid0 (4 TB) | Tesla P100 PCIe 16 GB |
| `s-nodus` (.18) | Banana Pi BPI-R4 Pro, aarch64 | 4C/4T | 4 GiB (3.8 usable) | 1 TB NVMe (+ 32 GB eMMC) | none |
| `s-gamma` (.15) | VPS (KVM guest) | 1 vCPU Cascadelake | 1 GiB (845 MiB usable) | 100 GB virtio (2 G root + 96 G `/persist`) | none |

The RAM column is what is physically installed (`dmidecode -t 17`); the figure
in parentheses is `MemTotal`, which is always lower because firmware, the iGPU
and CMA reserve memory before the kernel accounts for it. Do not size anything
from `MemTotal` alone -- the two R730s hold 16x 32 GiB DIMMs each, and report
503.7 GiB usable.

`s-gamma` is a rented VPS rather than a machine in the rack. It runs the site
gateway/router role and has no capacity to spare, so caches, builders and other
stateful work do not belong on it.

Storage is the drive as sold (decimal TB/GB). `lsblk` prints binary, so a 4 TB
disk shows there as `3.7T` -- that is the same disk, not a smaller one; the table
uses the decimal figure so the two R730s read as the 4 TB machines they are.

`s-tau`'s 4 TB is a RAID0 of its two 2 TB disks: capacity without redundancy.
`nixos/server/*/build_disko/` is the authority on how each host's disks are laid
out; the table above describes the hardware, not the partitioning.

# Bringing up a fresh VPS

A rented box arrives with a provider image (Debian/Ubuntu) and a mailed root
password that is expired on first use. Two facts about that are worth writing
down, because both mislead:

- **The provider's "installed OS" is the image, not the running system.** A host
  that has been converged to NixOS still shows the original image in the panel
  (s-gamma reports Debian 13 while running NixOS). Any panel action that
  reinstalls or rescue-boots therefore gives you the *provider* image, so
  recovering a NixOS host means: provider image -> `nixos-anywhere` again. The
  panel will never tell you that.
- **Nothing durable should live on the VPS anyway.** The root filesystem is
  `tmpfs` and sops materialises secrets under `/run`; `/persist` is the only
  durable path, and on an ingress-only host it holds no state worth stealing.
  That is what makes a rebuild a ten-minute event rather than a data migration,
  and it is why encryption-at-rest on a box with no TPM is not worth chasing.

## Step 0: key-only ssh

```bash
./scripts/bootstrap-vps.sh <host-or-address>
tmux attach -t vpsbootstrap        # optional, while it runs
```

The script fetches the dashboard with `nix run` (no local checkout) and drives
the whole login in a dashboard-managed pane: it takes the forced password
change, installs `~/.ssh/id_ed25519.pub`, proves that `ssh -o BatchMode=yes`
works, and only then sets `PasswordAuthentication no`. The replacement password
lands in `~/.config/<host>-root-password` (0600); the provider password is read
with `read -s` and handed to the pane through a 0600 temp file, so it is never an
argument, never in shell history and never echoed.

Three details are the whole reason the script exists, and each was learned by
breaking it:

- **The prompt is `New password:`, with no `Current password:` step.** The
  password already authenticated the session, so sshd only asks for the new one.
  A driver waiting for "Current password:" hangs.
- **Answer after the prompt, never up front.** Piping the answers into the pty
  is consumed before the tty turns echo off, so both passwords are written into
  the log. Answering from a real prompt keeps them off the screen.
- **The connection closes once the password changes.** The key install is a
  second login with the new password, and password auth is disabled only after
  `BatchMode` has been proven to work -- otherwise a broken key is a lockout.

## What the script deliberately does not do

- **Nebula identity and the sops recipient.** The host needs
  `nebula-host-crt`/`-key`/`ca-crt` plus its lighthouses' addresses in
  `secrets/<host>.yaml`, and `.sops.yaml` needs an age recipient derived from
  the host's `/persist` SSH host key. Signing that certificate uses the fleet
  CA, so it is a deliberate, supervised step, not a side effect of bootstrap.
- **DNS.** The provider's nameservers stay where they are; only `A`/`AAAA` (and
  never `NS`) move, so a failed experiment is a record flip back.
- **The OS install.** `nixos-anywhere --flake .#<host> root@<address>` wipes the
  box; run it once the host config and its secrets exist.
