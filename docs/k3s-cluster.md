# k3s clusters: state, storage, and high availability

## Three isolated trust-zone clusters

Each environment runs its own k3s control plane, three-member external etcd
datastore and Nebula overlay. The parameterized registry is
`profiles/nixos/containers/k3s-clusters.nix`; overlay data is in
`profiles/nixos/network/nebula-clusters.nix` and consumed by
`profiles/nixos/network/nebula-cluster.nix`. `nebula.mesh` (`100.64.0.0/24`)
remains separate for fleet management, builds and Git-mirror traffic.

| Environment | Cluster servers | Third etcd member | Overlay / tun | Lighthouse | Overlay SOPS |
| --- | --- | --- | --- | --- | --- |
| `prod` | `s-k3s-sigma-prod` (`100.67.0.23`), `s-k3s-tau-prod` (`100.67.0.24`) | `s-delta-prod` (`100.67.0.20:12379/12380`) | `100.67.0.0/24`, `nebula.prod` | `100.67.0.20:4246` | `secrets/s-k3s-*-prod.yaml`, `secrets/s-delta-prod-nebula.yaml`, CA `secrets/nebula-prod-ca.yaml` |
| `preprod` | `s-k3s-sigma` (`100.66.0.22`), `s-k3s-tau` (`100.66.0.21`) | `s-delta` (`100.66.0.20:2379/2380`) | `100.66.0.0/24`, `nebula.preprod` | `100.66.0.20:4242` | `secrets/s-k3s-sigma.yaml`, `secrets/s-k3s-tau.yaml`, CA `secrets/nebula-preprod-ca.yaml` |
| `testing` | `s-k3s-sigma-testing` (`100.68.0.21`), `s-k3s-tau-testing` (`100.68.0.22`) | `s-delta-testing` (`100.68.0.20:13379/13380`) | `100.68.0.0/24`, `nebula.testing` | `100.68.0.20:4247` | `secrets/s-k3s-*-testing.yaml`, `secrets/s-delta-testing-nebula.yaml`, CA `secrets/nebula-testing-ca.yaml` |

Each cluster has its own etcd token, CA/member certificates in a per-environment
SOPS document (`secrets/etcd-{prod,preprod,testing}-cluster.yaml`), k3s join
token/encryption config (`secrets/k3s-prod-cluster.yaml`,
`secrets/k3s-cluster.yaml`, `secrets/k3s-testing-cluster.yaml`) and domain
document (`secrets/k3s-cluster-{prod,staging,testing}.yaml`; the legacy
`staging` filename is the `preprod` environment). `preprod` keeps the
`pending` deploy-key/registry items in `secrets/k3s-cluster.yaml`; its
`domains/web` list is retired and empty so no domain is served by two
clusters. k3s Flannel is pinned to that environment's overlay interface, and
etcd/k3s snapshot scripts only know their own members.

`s-delta` is the public edge and the always-on third etcd voter for all three
clusters (distinct ports/data dirs/tokens/SOPS). It is also lighthouse in all
three overlays. `s-gamma` is a member of the same three overlays (each with its
own per-environment certificate document) and imports the same portable
`profiles/nixos/network/edge-ingress.nix` role, so the public edge can move to
`s-gamma` without rejoining a cluster. Forwarding between distinct `nebula.*`
devices is dropped on both edge hosts; the only cross-overlay path is the edge
host itself dialing each cluster ingress endpoint over that cluster's overlay.

`secrets/s-delta-runtime.yaml` `context_edge_routes` maps each environment's
domain set to its own cluster ingress on its own overlay (`100.67.0.23`,
`100.66.0.21`, `100.68.0.21` with per-environment ports/upstreams);
`security_txt_domains` and `ingress/env` carry the same domain set. The same
table is shipped as `secrets/s-gamma-edge.yaml` for the `s-gamma` edge role.
The old local shared ingress (`127.0.0.1:8080`) is no longer referenced by any
route.

## Control-plane state

- `/var/lib/rancher` stays on the persisted virtiofs share (`/persist`). It
  holds the rendered manifests, k3s TLS/credential material, and etcd
  snapshots.
- Containerd's image/snapshot store and the etcd member data
  (`/persist-state/etcd`) live on each VM's local `/persist-state` disk
  (`state.qcow2` on the host, `/dev/vdb` in the guest) because overlayfs
  cannot run on the virtiofs share and etcd needs a local block filesystem.
- Each environment has its own three etcd members (see the table above) with
  mutual-TLS certificates from `secrets/etcd-{prod,preprod,testing}-cluster.yaml`
  and its own token. Each k3s server's datastore client list contains only its
  own local member plus that environment's always-on `s-delta` member; the
  other server VM is deliberately not in that client pool so its outage cannot
  stall the surviving API server. No server reads another environment's etcd
  document or overlay.
  The controller-manager and cloud-controller-manager leader leases use
  60s/40s deadlines and node-monitor-grace-period is 30s.
- Secrets at rest use the `k3s/encryption_config` key in the shared
  `secrets/k3s-cluster.yaml` (alongside `k3s/token`, the web domain list and
  the deploy key), installed at
  `/var/lib/rancher/k3s/server/cred/encryption-config.json`. Each Authentik
  environment has its own nested SOPS document
  (`secrets/k3s-cluster-prod.yaml`, `secrets/k3s-cluster-staging.yaml`,
  `secrets/k3s-cluster-testing.yaml`) with `authentik/*` and `domains` keys.
  The SOPS files use two-space YAML indentation.
- `k3s-etcd-snapshot.timer` on each external-etcd server (shared and prod)
  writes daily `etcd-<host>-<timestamp>.db` snapshots with
  `etcdctl snapshot save`, trying each member of its own cluster in turn and
  retaining 14 days. The member list and certificate secret names come from
  that cluster's etcd instance configuration, never hardcoded in the k3s
  profile.

The earlier s-k3s-sigma agent-join blocker is gone: sigma is now a server
using the same external etcd datastore and certificate set as tau. Its SOPS age
recipient is included in the etcd secret rule so it can read its etcd client
certificate.

## Storage and availability

- `local-path` storage is disabled (`--disable=local-storage`). Longhorn 1.13
  is the only StorageClass (`longhorn`, default), with two replicas per volume
  and strict node anti-affinity. Zone anti-affinity remains soft
  (`replica-zone-soft-anti-affinity=true`) because the nodes have no
  `topology.kubernetes.io/zone` label.
- Longhorn's replica store is a 12 GiB ext4 loop image at
  `/persist-state/longhorn.img`, mounted at `/var/lib/longhorn` before k3s
  starts and grown automatically from older 8 GiB images. Longhorn setup is
  server-only; the tainted `s-delta` ingress agent never mounts a replica
  store. The `storage-over-provisioning-percentage` setting is 150 so the three
  environments' declared PVCs (about 10 GiB total, two replicas each) schedule
  across the two 12 GiB stores.
- Longhorn invokes host tools through `nsenter` by bare name, so `iscsiadm`,
  `dmsetup`, `blkid`, `mkfs.ext4`, `mkfs.xfs`, `mount.nfs`, `cryptsetup`,
  `modprobe`, `fstrim`, `mount`, and `umount` are exposed under `/usr/bin` and
  `/usr/sbin` by tmpfiles; `dm_crypt` is loaded at boot.
- The service runs three isolated environments: `prod` (SOPS `domains` in
  `secrets/k3s-cluster-prod.yaml`) in namespaces `admin`/`authentik` (existing
  PVCs retained), `staging` (`secrets/k3s-cluster-staging.yaml`) in
  `staging-admin`/`staging-authentik`, and `testing`
  (`secrets/k3s-cluster-testing.yaml`) in
  `testing-admin`/`testing-authentik`. Each environment has its own Authentik
  DB/credentials, admin-app SQLite state, OIDC issuer, and Longhorn PVCs; only
  the public static site is shared across the `domains/web` list in
  `secrets/k3s-cluster.yaml`.
- The service PVCs in every environment (`admin-app-data`, `authentik-data`,
  `authentik-backup`, `data-authentik-postgresql-0`) are Longhorn volumes.
  On feature-flag changes the admin-app republishes the per-tenant target flake
  and calls the hosted provisioner `/apply-features` endpoint or the self-hosted
  portal SSH ingress; the target runs `nixos-upgrade.service` and the shared
  `target_apps.py` setup helper starts the enabled applications when `/mnt` is
  unlocked. The runtime sync copies `app_packml.py`, `target_apps.py`, the
  provisioner and the target tree into `/persist/srv/autopersist/runtime`, so
  this cluster documentation tracks the service checkout consumed by both
  k3s servers.
- Mail runs as a single-replica k3s Deployment (`mail` namespace) on one
  `mail-data` Longhorn PVC (1 GiB, mounted at `/var/vmail`, `/var/lib/postfix`,
  `/var/lib/dovecot` and `/var/lib/mail`). The image is built from the same
  NixOS mail module as the old host service; its tag is content-addressed and
  the image is linked into `/var/lib/rancher/k3s/agent/images` after the
  persisted bind mount so both servers import the identical image at boot.
  Mail pods tolerate not-ready/unreachable for 30s and use Recreate strategy so
  the ReadWriteOnce volume moves to the surviving server on node loss.
- Each environment deploys from its own branch of the service repository:
  `prod` -> `prod`, `staging` -> `staging`, `testing` -> `main`. The sync
  checks out each branch under `/persist/srv/autopersist/checkouts/<env>` and
  uses `/persist/srv/autopersist/state/<env>`; the admin-app image is built on
  the physical host (`s-tau` for `s-k3s-tau`, `s-sigma` for `s-k3s-sigma`) into
  the host Nix store, which is already mounted read-only in the guest as
  `/nix/.ro-store`. The host publishes a revision-stamped
  `state/<env>/admin-image.tar` symlink plus `admin-image.revision`; the guest
  waits for and pushes that store path, so it does not build a multi-GiB Nix
  closure in its ephemeral store. The image is tagged
  `docker.io/library/admin-app:<revision>` and referenced by that immutable
  tag, so promoting a tested commit moves the branch and a rollback returns to
  the earlier revision tag.
- The k3s guest's writable Nix overlay (`/nix/.rw-store`) is backed by its
  ephemeral 64 GiB qcow2 root disk on the host, not a 20 GiB tmpfs. Runtime
  target builds still happen in the guest; the host-side admin-image build and
  the larger root disk keep the store from filling and preserve memory for
  k3s workloads.
- Each environment was verified after rollout with the full live password +
  TOTP OIDC flow (admin login, client creation, client login with forced TOTP
  enrolment, surface binding, cleanup); fresh internet.nl website tests score
  100% for all three domains with DNSSEC existence and validity passing.
  Service pods have no fixed node selector and tolerate not-ready/unreachable nodes for 30 seconds
  so a lost VM is rescheduled to the survivor. Authentik server, worker, and
  PostgreSQL are co-located on one node by required pod affinity because the
  shared media volume is ReadWriteOnce.
- CoreDNS is deployed as `coredns-ha` with two replicas and required host
  anti-affinity (the built-in single-replica addon is disabled, and its stale
  `coredns.yaml` is removed before k3s starts). The static site and acme-dns
  also run two replicas spread one per VM. Both k3s servers run
  `autopersist-sync`, so each pushes the admin image built on its physical host
  into the environment registry and renders the same manifests; the surviving
  VM can therefore pull the revision-tagged image from that in-cluster registry.
- Longhorn's `longhorn-global-manager` Deployment is scaled to zero and replaced
  by the `longhorn-global-manager-ha` DaemonSet (one pod per node) so the
  cluster-wide pod-deletion/PV controller has a warm standby on both nodes.
  Each CSI controller Deployment runs two replicas with hard anti-affinity,
  one per node. The Helm release is kept deployed; a fresh boot runs the k3s
  HelmChart job and upgrades/applies the chart without interrupting a rollout.
- Traefik runs as the `traefik` DaemonSet on both control-plane servers
  (hostPort 80/443). `s-delta` runs a separate `traefik-ingress` DaemonSet,
  pinned to the `ingress-node=true` label and tolerating the ingress taint,
  listening on 8080/8443. `s-delta`'s nginx remains the public TLS/ACME/cache
  edge for HTTP and proxies HTTP only to the local ingress at
  `127.0.0.1:8080`; `/healthz` is proxied to the real backend instead of being
  answered locally by nginx. When `s-k3s-tau` is down, `s-k3s-sigma` keeps the
  control plane and reschedules pods to itself; public requests fail fast while
  endpoints move and recover without the edge dialling a dead node.
- ServiceLB is enabled on both servers. The mail `Service` is a real
  `LoadBalancer` whose ServiceLB DaemonSet is allow-listed to `s-delta` through
  the documented `svccontroller.k3s.cattle.io/enablelb=true` node label, with
  the ingress taint tolerated via
  `svccontroller.k3s.cattle.io/tolerations`. ServiceLB therefore owns raw IPv4
  ports 25/587/143 on `s-delta` and follows the mail pod's endpoints when it
  moves between `s-k3s-tau` and `s-k3s-sigma`. nginx keeps only TLS termination
  for 465/993 (serving the public ACME certificate) and the IPv6 listeners for
  25/587/143; both dial `127.0.0.1` into the local ServiceLB host ports, so
  failover is still the Kubernetes Service, never a hardcoded node IP.
  Verified by stopping `s-k3s-sigma` while the mail pod was on it: the pod was
  evicted and rescheduled to `s-k3s-tau`, the Longhorn volume attached there,
  and IMAP/SMTP auth through the edge recovered.
- The production k3s cluster also imports the mail workload (`s-k3s-tau/mail.nix`)
  on both server VMs, with the production mailbox sets and its own
  `secrets/k3s-mail-prod.yaml` identity. Both prod server nodes carry
  `svccontroller.k3s.cattle.io/enablelb=true` so ServiceLB provides the mail
  Service on both nodes; the production PVC mounts `/var/dkim` plus the
  vmail/postfix/dovecot state and the image runs rspamd for DKIM/DMARC. Outbound
  SMTP is relayed only to the `s-gamma` overlay relay (`2525` on the cluster's
  Nebula overlay); host firewall rules reject direct SMTP egress and any
  fallback to `s-delta`, so an unavailable relay queues mail. The old `s-delta`
  relay module was removed.

## Checking it

```bash
sudo kubectl get nodes -o wide
sudo kubectl get storageclass
sudo kubectl -n longhorn-system get nodes.longhorn.io,volumes.longhorn.io
sudo systemctl list-timers | grep k3s-etcd-snapshot
# Preprod cluster etcd health
sudo etcdctl --endpoints=https://100.66.0.20:2379 \
  --cacert=/run/secrets/preprod_etcd_ca_crt \
  --cert=/run/secrets/preprod_etcd_s_k3s_tau_crt \
  --key=/run/secrets/preprod_etcd_s_k3s_tau_key \
  endpoint health -w table
# Production cluster etcd health (run on a prod server or s-delta)
sudo etcdctl --endpoints=https://100.67.0.23:2379,https://100.67.0.24:2379,https://100.67.0.20:12379 \
  --cacert=/run/secrets/prod_etcd_ca_crt \
  --cert=/run/secrets/prod_etcd_s_k3s_sigma_prod_crt \
  --key=/run/secrets/prod_etcd_s_k3s_sigma_prod_key \
  member list -w table
```
