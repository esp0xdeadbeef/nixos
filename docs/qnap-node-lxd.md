# QNAP LXD compute node (`s-qnap-node`)

`s-qnap-node` is a small NixOS LXD image built from this repository and run on
the QNAP NAS. It is an ordinary NixOS system closure; updates are built as
NixOS closures from this repo, dropped on the `qnap-node` NFS share, imported
by the in-container updater, removed, and rebooted into.

The container has no QTS/host credentials and does not mount `homes`,
`Public`, `Container` or the QTS root filesystem. Only the dedicated
`qnap-node` share is passed in (as `/mnt/qnap-node`).

## Build

Cross-build the aarch64 image on an x86_64 builder (the supported path from
`docs/cross-build-workarounds.md`):

```sh
nix build .#nixosConfigurations.s-qnap-node-cross-x86_64.config.system.build.images.lxc
nix build .#nixosConfigurations.s-qnap-node-cross-x86_64.config.system.build.images.lxc-metadata
system=$(nix build --no-link --print-out-paths .#nixosConfigurations.s-qnap-node-cross-x86_64.config.system.build.lxdNodeUpdateSystem)
scripts/qnap-node-update-bundle.sh "$system" lxd-node-update.tar.gz
```

The metadata and rootfs outputs are LXD image metadata and rootfs tarballs;
the update bundle is the self-contained NixOS closure (matching the LXD image
generation) consumed by the running container. The current image pair is
published directly on the `qnap-node` share at `/images/lxd.tar.xz` and
`/images/rootfs.tar.xz`; update bundles are staged in `/updates/`.

## Update flow

1. Build a new system (the normal repo change + cross build).
2. Produce the update bundle from `system.build.lxdNodeUpdateSystem` with
   `scripts/qnap-node-update-bundle.sh`.
3. As `s-agents` (using only the `qnap-node` share credentials), copy that
   `.tar.gz` bundle to `/updates/` on the [share] via a temporary `.part`
   filename and atomically `mv` it to `*.tar.gz`. The updater only consumes
   `*.tar.gz`, so a partially copied `.part` file can never be imported.
4. The container's `lxd-node-updater.timer` (every 15 seconds) imports the
   closure, validates `init`, switches `/nix/var/nix/profiles/system`,
   updates `/sbin/init`, deletes the bundle and reboots.
5. A failed bundle is left as `*.failed` for diagnosis and never reboots the
   container into a broken generation.

## LXD instance configuration

The LXD instance is named `qnap-nixos`; inside it the hostname is
`s-qnap-node` following the server naming convention. Requirements that live
in the LXD instance config, not in the image:

- `nictype = "bridged"`, `parent = "br0"`: full host bridge adapter on `br0`
  (own DHCP/LAN address; VLAN tagging inside the container can be layered on
  later with `netdev`/`network` units).
- `raw.lxc` cgroup2 mount for the QTS 5.2 kernel/LXD cgroup setup:

  ```yaml
  raw.lxc: |
    lxc.mount.auto = proc:rw sys:rw
    lxc.mount.entry = cgroup2 sys/fs/cgroup cgroup2 rw,nosuid,nodev,noexec,relatime 0 0
  ```

- `security.nesting = true` for nested containers. The image enables Docker
  with host networking (`iptables`/bridge disabled because the QTS 5.10 kernel
  lacks nftables) and carries the runc `fchmodat2` EFAULT fallback patch for
  the same kernel (`patches/runc-fchmodat2-efault-fallback.patch`).
- `limits.cpu = "3"`: the QNAP has 4 cores and one core is always kept back
  for QTS/the NAS itself. Verified inside the container as `nproc=3` and a
  3-core `Cpus_allowed_list`.
- `limits.memory = "28GB"`: caps the container at 28 GB so QTS and the NAS
  keep memory headroom on the 31.8 GB usable RAM.
- `limits.memory.swap = "false"`: the container does not use the host QTS swap
  (QTS exposes ~29 GB of host swap across its md swap partitions and 16 GB
  `qnap_swap` file; that swap is host-managed, not container swap).
- disk device: host source `/share/CE_CACHEDEV1_DATA/qnap-node` mounted at
  `/mnt/qnap-node` inside the container.
- No bind mounts of `homes`, `Public`, `Container`, or the QTS root tree.

QTS Container Station's LXD integration expects LXD containers to be created
in privileged mode on this NAS; the image still drops host capabilities and
device access is limited to the container's own rootfs plus the single share
mount. Do not add host mounts to work around missing files.

## Cluster-box and caching role

`s-qnap-node` is intended to be integrated into the k3s cluster as a
cluster-box/container host, not just a one-off test container. Its containers
should be deployed from the cluster through the normal cluster workload path,
with the repo/desired state supplied from the cluster side (via the
`qnap-node` share or cluster control plane), while the in-container updater
continues to own image-generation replacement. Candidate roles to evaluate
and choose between: Nix binary cache (`Attic`/`harmonia`/`nix-serve`),
container image cache/mirror, build/CI worker, or other cluster caching
add-on, with explicit disk/CPU/memory/network limits and rollback. The 3-core
LXD limit keeps one QNAP core reserved for QTS regardless of which role wins.
The follow-up tasks are `p0-qnap-node-k3s-join` (cluster join) and
`p0-qnap-node-usage-cache-cluster-box` (usage/update contract and cluster-box
role evaluation).
