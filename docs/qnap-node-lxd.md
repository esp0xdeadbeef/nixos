# QNAP LXD compute node (`s-qnap-node`)

> **CRITICALITY: CRITICAL.** The QNAP NAS host is critical infrastructure and
> must stay available for QTS and the NAS itself. `s-qnap-node` is a
> **CRITICAL LXD appliance** on that host: treat the outer LXD instance, the
> `qnap-node` share, the updater and the node's network/storage as critical.
> Do not run destructive experiments on the QNAP host or on the outer LXD
> instance. The outer LXD instance is host-root equivalent on this QTS setup
> (see the privileged-LXD warning below); context separation is provided by
> unprivileged LXC/NixOS containers *inside* `s-qnap-node`, not by the outer
> LXD boundary. Keep the outer LXD instance minimal and reserve one QNAP core
> for QTS with `limits.cpu = "3"`.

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
- `/dev/net/tun` device for Nebula (utun/tun inside the container), with the
  container-local device cgroup allowing it:

  ```yaml
  raw.lxc: |
    lxc.mount.auto = proc:rw sys:rw
    lxc.mount.entry = cgroup2 sys/fs/cgroup cgroup2 rw,nosuid,nodev,noexec,relatime 0 0
    lxc.cgroup2.devices.allow = c 10:200 rwm
    lxc.mount.entry = /dev/net/tun dev/net/tun none bind,create=file
  ```

- `limits.cpu = "3"`: the QNAP has 4 cores and one core is always kept back
  for QTS/the NAS itself. Verified inside the container as `nproc=3` and a
  3-core `Cpus_allowed_list`.
- `limits.memory = "28GB"`: caps the container at 28 GB so QTS and the NAS
  keep memory headroom on the 31.8 GB usable RAM.
- `limits.memory.swap = "false"`: the container does not use the host QTS swap
  (QTS exposes ~29 GB of host swap across its md swap partitions and 16 GB
  `qnap_swap` file; that swap is host-managed, not container swap).
- disk device: host source `/share/CE_CACHEDEV1_DATA/qnap-node` mounted at
  `/mnt/qnap-node` inside the container. This is the only host path passed in.
- No bind mounts of `homes`, `Public`, `Container`, or the QTS root tree. No
  QNAP QTS/admin credentials are injected into the image or the credential
  directory; the container has no QNAP host root shell or host filesystem
  access beyond the dedicated share.

QTS Container Station's LXD integration expects LXD containers to be created
in privileged mode on this NAS, and privileged LXD is **host-root equivalent**
(initial user namespace, full-ish capability bounding set). The QNAP host is
CRITICAL and this outer LXD appliance is CRITICAL: do not add host mounts and
treat the outer LXD container as a host-level trust boundary. The normal LXC
containers in this repo use `lxc.idmap = u 0 100000 65535` / `g 0 100000 65535`
and `lxc.include .../userns.conf`; an unprivileged LXD copy on this QTS kernel
currently fails during NixOS systemd boot with `Failed to create /init.scope
control group: Permission denied`, and dropping CAP_SYS_ADMIN from a privileged
container breaks systemd-networkd/Nebula/k3s (they need CAP_SYS_ADMIN in the
privileged container). Do not claim the image drops host capabilities.

### Context-segmented containers inside s-qnap-node

Context/workload separation is implemented **inside** the CRITICAL LXD
appliance with unprivileged LXC/NixOS containers, using the same idmap model
as the repo's normal LXC profile:

- `lxc.idmap = u 0 100000 65535`
- `lxc.idmap = g 0 100000 65535`
- `lxc.include .../common.conf` and `.../userns.conf`
- `lxc.apparmor.profile = unconfined` (QTS kernel has no AppArmor support)

Verified on this QTS kernel: an unprivileged nested LXC container boots NixOS
systemd, reports `uid_map 0 100000 65535`, sees no host/QNAP mounts or outer
processes, and cannot write host-global `/proc/sys` (for example
`/proc/sys/kernel/modprobe` is read-only/denied). Per-context containers should
each have their own rootfs, network namespace, restricted bind mounts, secrets
and resource limits; keep k3s/Nebula/caching workloads in those context
containers where practical instead of the outer LXD root. If the outer LXD
instance itself is compromised, it is still QTS host-root, so the QTS host and
the outer LXD appliance remain CRITICAL boundaries.

## k3s and Nebula join (testing cluster)

The node joins the isolated **testing** k3s cluster as an agent:

- k3s API: `https://100.68.0.21:6443` (testing control plane, over
  `nebula.testing`), node name `s-qnap-node`, node/flannel IP
  `100.68.0.23/24`.
- Nebula: `nebula.testing` overlay, non-lighthouse, UDP listen port `4250`,
  lighthouse `100.68.0.20:4247`.
- QTS' 5.10 kernel boots cgroup v1 while the LXD instance's cgroup2 mount has
  no controllers. The image therefore pins the cgroup-v1 capable k3s 1.34
  agent and wraps its `k3s agent` start in a private mount namespace that
  mounts the v1 controllers under `/sys/fs/cgroup`; systemd and QTS keep their
  own cgroup layout. The Nebula runtime config also makes `/dev/net/tun`
  accessible to its service user.
- Credentials are read at runtime only from the container-scoped share
  directory `/mnt/qnap-node/credentials`:

  ```text
  /mnt/qnap-node/credentials/k3s/token
  /mnt/qnap-node/credentials/nebula/testing/ca.crt
  /mnt/qnap-node/credentials/nebula/testing/host.crt
  /mnt/qnap-node/credentials/nebula/testing/host.key
  /mnt/qnap-node/credentials/nebula/testing/lighthouse-endpoint
  ```

  No SOPS files, SOPS age identities, `/run/secrets` material, QNAP host
  credentials, or `homes`/`Public`/`Container`/QTS-root mounts are used by the
  container. The k3s preflight and Nebula config generator fail closed if any
  share credential is missing or empty, and both wait for the share mount.
  k3s state (`/var/lib/rancher`, containerd, node credentials, instance id)
  stays in the container-local `/var/lib/lxd-node` directory, not on the NAS
  share and not on a hypothetical `/persist`.

Provision or refresh the share credentials from a host with the operator/SOPS
identity (for example `s-agents`) after the `qnap-node` share is mounted:

```sh
scripts/qnap-node-credentials.sh /mnt/qnap-node
```

The script decrypts only the testing-cluster join token, Nebula testing CA,
and lighthouse endpoint from SOPS, signs `s-qnap-node`'s Nebula host
certificate (`100.68.0.23/24`) once if the pair is absent, and writes the
files under `/mnt/qnap-node/credentials` without printing values. It never
uses QNAP/QTS host credentials. Rotate the Nebula identity by removing both
`host.crt` and `host.key` from the share and rerunning the script; updating
`k3s/token` is atomic on the next run.

### Verification

Config/hermetic join and isolation check (also runs the arm64 cross-build
platform guard):

```sh
scripts/check-qnap-node-k3s-join.sh
```

Image/update bundle preservation:

```sh
nix build .#nixosConfigurations.s-qnap-node-cross-x86_64.config.system.build.images.lxc
nix build .#nixosConfigurations.s-qnap-node-cross-x86_64.config.system.build.images.lxc-metadata
system=$(nix build --no-link --print-out-paths .#nixosConfigurations.s-qnap-node-cross-x86_64.config.system.build.lxdNodeUpdateSystem)
scripts/qnap-node-update-bundle.sh "$system" lxd-node-update.tar.gz
```

Live verification once the container is running in the testing lane:

```sh
# inside the container over its operator SSH access
scripts/qnap-node-join-verify.sh --node
# on a testing control-plane server (s-k3s-sigma-testing or s-k3s-tau-testing)
sudo k3s kubectl get nodes -o wide
scripts/qnap-node-join-verify.sh --cluster
```

`--cluster` fails unless the node `s-qnap-node` is registered with the
`Ready` condition true. The node check verifies only the dedicated share is
mounted (no `homes`/`Public`/`Container`/QTS mounts), every credential is on
the share, `nebula.testing` is up, and the k3s agent/preflight units are
active.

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
