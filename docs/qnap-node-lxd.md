# QNAP lxc-start compute node (`s-qnap-node`)

> **CRITICALITY: CRITICAL.** The QNAP NAS host is critical infrastructure and
> must stay available for QTS and the NAS itself. `s-qnap-node` is a
> **CRITICAL appliance** on that host: treat the host LXC runtime, the
> `qnap-node` share, the updater and the node's network/storage as critical.
> Do not run destructive experiments on the QNAP host or its outer runtime.
> The old privileged LXD instance is gone; the outer runtime is an
> unprivileged host `lxc-start` container whose root maps to host user
> the non-admin NAS service account (uid 1004, gid 100), not to host root. Context separation is additionally
> provided by unprivileged LXC/NixOS containers *inside* `s-qnap-node`. Keep
> the outer runtime minimal and reserve one QNAP core for QTS.

`s-qnap-node` is a small NixOS LXC image built from this repository and run on
the QNAP NAS with host `lxc-start`. It is an ordinary NixOS system closure;
updates are built as NixOS closures from this repo, dropped on the `qnap-node`
NFS share, imported by the in-container updater, removed, and rebooted into.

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

The metadata and rootfs outputs are image metadata and rootfs tarballs; the
rootfs tarball is the source for the host `lxc-start` rootfs, and the update
bundle is the self-contained NixOS closure consumed by the running container.
The current image pair is published directly on the `qnap-node` share at
`/images/lxd.tar.xz` and `/images/rootfs.tar.xz`; update bundles are staged in
`/updates/`.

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

## Host lxc-start runtime

The QTS host is not managed by NixOS; it runs a Nix-installed `lxc-start`
(7.0.0 from `nixpkgs#lxc`) as the runtime for a single NixOS container named
`s-qnap-node` (hostname `s-qnap-node`). The configuration and supervisor live
on the `qnap-node` share (copies in `scripts/qnap-node-lxc/`):

- Host Nix CLI: Nix 2.35.6 is installed at
  `/share/CE_CACHEDEV1_DATA/nix`, bind-mounted at `/nix`, with the CLI symlink
  at `/usr/local/bin/nix`. Nix state/cache uses the dedicated non-admin NAS
  home for uid 1004 under `/share/homes/`, never the `admin` home. `/nix` and
  `/etc/nix/nix.conf` are recreated by the host supervisor on boot because the
  QTS root filesystem is tmpfs.
- LXC config (`/share/CE_CACHEDEV1_DATA/qnap-node/lxc/s-qnap-node/config`):
  `common.conf` + `userns.conf`, `lxc.apparmor.profile = unconfined`, and the
  idmap `u 0 1004 1`, `u 1 100000 65535`, `g 0 100 1`, `g 1 100000 65535`.
  Container root is the non-admin NAS service account (uid 1004, gid 100);
  the rest of the container IDs map to the unprivileged 100000 range. No host root inside the
  container.
- Rootfs lives on the share at `lxc/s-qnap-node/rootfs` (ownership 1004:100),
  with `/mnt/qnap-node` bind-mounted from the dedicated share. No bind mounts
  of `homes`, `Public`, `Container`, or the QTS root tree; no QNAP QTS/admin
  credentials are injected.
- Network: veth on the host `br0` with a stable MAC (`92:96:4a:96:2e:2d`),
  DHCP/IPv6 RA handled by systemd-networkd inside the container. This gives
  the node its own LAN address and allows VLAN/tunnel layering.
- Cgroups: QTS boots hybrid/v1 cgroups and NixOS systemd 262 refuses to boot
  unprivileged unless `/sys/fs/cgroup` is a writable delegated cgroup2 subtree.
  The host supervisor mounts cgroup2 at `/run/lxc-cgroup2`, creates
  `/run/lxc-cgroup2/lxc/s-qnap-node` owned by 1004:100, and bind-mounts it into
  the container as `/sys/fs/cgroup`. `lxc.hook.start-host`
  (`scripts/qnap-node-lxc/move-cgroup.sh`) moves the container init into that
  subtree after LXC creates it; otherwise systemd fails with `Failed to
  allocate manager object: Permission denied`.
- Resource limits live in the same start-host hook on the v1 controllers:
  `cpuset.cpus = 0-2` (one QNAP core kept for QTS; verified `nproc=3`), and
  `memory.limit_in_bytes` / `memory.memsw.limit_in_bytes = 30064771072`
  (28 GiB, no swap beyond memory).
- Tunnels: QTS creates `/dev/net/tun` with mode 000 after boot, and
  unprivileged container root cannot chmod a host-owned device node inside the
  container. The supervisor creates a host device node `/run/qnap-node-tun`
  (`c 10 200`, 1004:100, 0666) and the container bind-mounts it as
  `/dev/net/tun`; `/dev/kmsg` is provided the same way via
  `/run/qnap-node-kmsg` (`c 1 11`) for the k3s wrapper. Verified with
  `ip tuntap add dev tun-test mode tun` and a live `nebula.testing` interface.
- Containers inside are still unprivileged-capable: the image keeps the
  Docker/runc EFAULT patch
  (`patches/runc-fchmodat2-efault-fallback.patch`) and nested unprivileged LXC
  works with the same idmap/userns model. QTS has no nftables, so Docker uses
  host networking without bridge/NAT iptables.

Auto-start and restart are handled on the host without a long-running cron
job: `/etc/config/crontab` has a once-per-minute watchdog calling
`/share/CE_CACHEDEV1_DATA/qnap-node/lxc/run-s-qnap-node.sh`. The watchdog
returns immediately and starts a detached `--supervise` process with a lock
in `/run/qnap-lxc-supervisor.lock`; the supervisor starts `lxc-start -F` and
restarts it when it exits. It also recreates `/nix`, `/etc/nix/nix.conf`,
`/usr/local/bin/nix`, the cgroup2 delegation mount, the device nodes and the
LXC include symlink on boot. Verified by stopping the container, killing the
supervisor and forcing a QTS reboot; the cron watchdog brings the container
back with the same MAC/IP and working `/dev/net/tun` and `/dev/kmsg`.

The previous privileged Container Station LXD instance (`qnap-nixos`) and its
LXD image were removed. Unprivileged LXD failed to boot NixOS systemd on this
QTS kernel; the host `lxc-start` runtime plus the cgroup2 delegation hook is
the replacement, and it no longer grants host-root equivalence.

### Context-segmented containers inside s-qnap-node

Context/workload separation is implemented **inside** `s-qnap-node` with
unprivileged LXC/NixOS containers, using the same idmap model as the repo's
normal LXC profile:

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
containers where practical instead of the outer container root. The QTS host
and `s-qnap-node` remain CRITICAL boundaries because the host share and the
NFS write identity are still host-visible.

## k3s and Nebula join (testing cluster)

The node joins the isolated **testing** k3s cluster as an agent:

- k3s API: `https://100.68.0.21:6443` (testing control plane, over
  `nebula.testing`), node name `s-qnap-node`, node/flannel IP
  `100.68.0.23/24`.
- Nebula: `nebula.testing` overlay, non-lighthouse, UDP listen port `4250`,
  lighthouse `100.68.0.20:4247`.
- QTS' 5.10 kernel boots cgroup v1 while the delegated cgroup2 mount has no
  controllers. The image therefore pins the cgroup-v1 capable k3s 1.34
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

Hermetic contract test for the join verification itself (fakes the mount,
`ip` and `systemctl` seams; no QNAP host needed):

```sh
scripts/test-qnap-node-join-verify.sh
```

## Cluster-box and caching role

`s-qnap-node` is intended to be integrated into the k3s cluster as a
cluster-box/container host, not just a one-off test container. Its containers
should be deployed from the cluster through the normal cluster workload path,
with the repo/desired state supplied from the cluster side (via the
`qnap-node` share or cluster control plane), while the in-container updater
continues to own image-generation replacement. Candidate roles to evaluate
and choose between: Nix binary cache (`Attic`/`harmonia`/`nix-serve`),
container image cache/mirror, build/CI worker, or other cluster caching
add-on, with explicit disk/CPU/memory/network limits and rollback. The
follow-up tasks are `p0-qnap-node-k3s-join` (cluster join) and
`p0-qnap-node-usage-cache-cluster-box` (usage/update contract and cluster-box
role evaluation). The outer container is capped to 3 cores and 28 GiB with no
swap via the start-host cgroup hook, keeping one QNAP core reserved for QTS.
