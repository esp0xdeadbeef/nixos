# s-k3s-tau — k3s control-plane node (guest of s-tau)

Mesh address `100.64.0.21`. Together with `s-k3s-sigma` (`100.64.0.22`) and the
third etcd member on `s-delta` (`100.64.0.20`) this guest forms the
three-member control plane. Both k3s guests are `server` nodes using the
external etcd datastore; either VM can be lost while the remaining two etcd
voters keep quorum. Traefik runs as a DaemonSet on both VMs, while a separate
ingress-only `traefik-ingress` DaemonSet runs on the tainted `s-delta` k3s agent;
`s-delta`'s nginx edge terminates public TLS/ACME and proxies only to that local
ingress at `127.0.0.1:8080`. The k3s API is dialled over the mesh only, at
`https://100.64.0.21:6443` and `https://100.64.0.22:6443`.

## Two files must exist on the host before the first boot

Both live in the guest's persistent disk on its host, `/persist/vm-persists/s-k3s-tau`,
and both are *seeded*, never generated at boot: the age recipient in `.sops.yaml`
is derived from the first, and the second is what `sops-install-secrets` reads
during activation.

```bash
# 1. SSH host key -- the sops age recipient is derived from this
ssh-keygen -t ed25519 -N '' -C s-k3s-tau-host -f ~/.config/s-k3s-tau/ssh_host_ed25519_key
nix run nixpkgs#ssh-to-age -- -i ~/.config/s-k3s-tau/ssh_host_ed25519_key.pub   # -> .sops.yaml anchor

# 2. age identity for sops-nix. NOT the ssh key: sops-nix reads this exact path,
#    and without it activation fails with
#    "cannot read keyfile '/persist/root/.config/sops/age/keys.txt'"
#    (the guest then comes up with no /run/secrets, so nebula-mesh restarts
#    forever and 100.64.0.21 never appears -- which looks like a k3s fault and
#    is not one).
nix run nixpkgs#ssh-to-age -- -private-key -i ~/.config/s-k3s-tau/ssh_host_ed25519_key \
  > identity.txt
install -d -m700 /persist/vm-persists/s-k3s-tau/root/.config/sops/age
install -m600 identity.txt /persist/vm-persists/s-k3s-tau/root/.config/sops/age/keys.txt
shred -u identity.txt
```

## Checking it

```bash
# from any mesh host
timeout 5 curl -k https://100.64.0.21:6443/version     # 401 Unauthorized == alive
vm-list | grep s-k3s-tau
sudo vm-exec s-k3s-tau sh -c 'ip -br a | grep 100.64; systemctl is-active k3s'
```

## High availability and storage

- The k3s API datastore is an external three-member etcd cluster: one member on
  `s-delta` and one on each k3s VM, with mutual TLS and etcd data on
  `/persist-state/etcd` (the VMs) or `/var/lib/etcd` persisted under
  `/persist/var/lib/etcd` (`s-delta`). Both k3s servers point at the external
  etcd endpoints and encrypt Secrets at rest with the SOPS-supplied
  `k3s/encryption_config` key from `secrets/k3s-cluster.yaml`, installed to
  `/var/lib/rancher/k3s/server/cred/encryption-config.json`.
- `k3s-etcd-snapshot.timer` on each server writes a daily `etcdctl snapshot
  save` snapshot to `/var/lib/rancher/k3s/server/db/snapshots/etcd-<host>-*.db`,
  trying each etcd member in turn and keeping 14 days.
- Longhorn 1.13 is deployed with the `longhorn` StorageClass as the default and
  `local-path` storage disabled. Each k3s VM mounts a 12 GiB ext4 loop image at
  `/persist-state/longhorn.img` on `/var/lib/longhorn`; defaults are two
  replicas with strict node anti-affinity (zone anti-affinity stays soft
  because the nodes have no `topology.kubernetes.io/zone` label). Longhorn
  host-namespace tools (`iscsiadm`, `dmsetup`, `blkid`, `mkfs.*`, `mount.nfs`,
  `cryptsetup`, `mount`, `umount`, …) are linked into `/usr/bin` and `/usr/sbin`
  by tmpfiles because nsenter invokes them by bare name.
- All service PersistentVolumeClaims use `longhorn`: `admin-app-data`,
  `authentik-data`, `authentik-backup`, `data-authentik-postgresql-0`, and the
  mail workload's `mail-data` (1 GiB, mounted at `/var/vmail`,
  `/var/lib/postfix`, `/var/lib/dovecot` and `/var/lib/mail`). Workloads have no
  fixed node selector; app and mail pods carry 30-second not-ready/unreachable
  tolerations so a lost VM is rescheduled to the survivor.
  Authentik `server`, `worker`, and PostgreSQL are co-located by required pod
  affinity because the shared media PVC is ReadWriteOnce.
- The service runs three isolated environments in the cluster: `prod`
  (`secrets/k3s-cluster-prod.yaml`, namespaces `admin`/`authentik`), `staging`
  (`secrets/k3s-cluster-staging.yaml`, `staging-admin`/`staging-authentik`),
  and `testing` (`secrets/k3s-cluster-testing.yaml`,
  `testing-admin`/`testing-authentik`). Each file has nested `authentik/*` and
  `domains` keys with two-space YAML indentation. Each environment has its own
  Authentik instance,
  PostgreSQL and admin-app PVCs on Longhorn, SOPS credentials, OIDC issuer,
  and ingress hostnames. Staging/testing PVCs are sized 256Mi/256Mi/512Mi/1Gi
  to fit within the 12 GiB Longhorn replica disks alongside prod's existing
  volumes.
- CoreDNS is declared as `coredns-ha` with two replicas and required host
  anti-affinity after disabling the built-in single-replica addon; the public
  page and acme-dns also run two replicas spread one per VM (Recreate update
  strategy where host ports/anti-affinity would otherwise deadlock rolling
  updates). Both k3s servers run `autopersist-sync`, consuming the admin image
  built on their physical host into the host Nix store mounted read-only in the
  guest and pushing it to the environment registry, so the surviving server
  can serve the admin-app revision without an external registry.
- Longhorn's `longhorn-global-manager` Deployment is scaled to zero and replaced
  by the `longhorn-global-manager-ha` DaemonSet (one pod per node) so the
  cluster-wide pod/deletion controller always has a warm standby; each CSI
  controller Deployment runs two replicas with hard anti-affinity (one per VM).
- Mail is a k3s Deployment on the shared `mail-data` Longhorn PVC. Both servers
  import the same content-addressed mail image at boot (linked into
  `/var/lib/rancher/k3s/agent/images` after the persisted bind mount) and
  render the same `mail` namespace manifests. ServiceLB, restricted to the
  `s-delta` ingress node with the documented `enablelb=true` label, exposes the
  mail Service as a LoadBalancer on raw IPv4 ports 25/587/143; `s-delta` nginx
  terminates TLS for 465/993 and carries the IPv6 listeners into the local
  ServiceLB ports. A stopped node's mail pod is rescheduled to the surviving
  server with its PVC and maildirs intact.

## The admin area, the per-client areas, and Authentik

The service deployment lives in the private
`esp0xdeadbeef/autonomous-pentesting-service` repository. It is not a Nix flake
input here: this guest has an `autopersist-sync` service/timer that clones or
updates that repository at runtime with a SOPS-supplied read-only GitHub
deploy key (the same runtime-sync pattern as `www` on `s-gamma`), then runs the
checkout's own
`deploy/sync-runtime.sh`. Each environment tracks its own branch of that
repository as configured in `autopersist.nix`: `prod` deploys `prod`, `staging`
deploys `staging`, and `testing` deploys `main`. Promotion moves the target
environment branch to a commit already tested in the preceding environment;
the sync checks out each branch separately under
`/persist/srv/autopersist/checkouts/<environment>`, with image-build state at
`/persist/srv/autopersist/state/<environment>`. The per-environment domain
lists plus the per-environment `authentik/*` and `domains` keys are read from
`secrets/k3s-cluster-{prod,staging,testing}.yaml` and passed in by this host's
SOPS declarations. Both k3s servers import this runtime-sync module and run the
same sync service and timer, so either surviving server can render manifests
and has each environment's revision-tagged admin-app image in its shared
registry. The physical host builds `admin-image` into its Nix store from the
guest's checkout on a 30-second timer and publishes
`state/<env>/admin-image.tar` (a GC-rooted symlink) plus
`admin-image.revision`; the guest's symlinked `/nix/store` lowerdir exposes the
result without copying it into the ephemeral guest store. The guest's writable
Nix overlay lives on its 64 GiB ephemeral qcow2 root disk instead of tmpfs.

`deploy/sync-runtime.sh` owns the deployment logic for the selected
environment (`prod`, `staging`, or `testing`):

- renders each environment's Authentik workload, Secret, blueprint ConfigMap
  and canonical `auth.<environment-domain>` Ingress into
  `/var/lib/rancher/k3s/server/manifests/` (files are environment-prefixed for
  staging/testing; prod keeps the existing addon filenames);
- renders each environment's admin-app Deployment, Service, PVC, Secret and
  wildcard `*.<environment-domain>` Ingress;
- uses separate namespaces (`admin`/`authentik` for prod, `staging-admin`/
  `staging-authentik`, `testing-admin`/`testing-authentik`) on the shared k3s
  cluster, with separate Authentik PostgreSQL and admin-app SQLite PVCs,
  separate credentials, and separate hosts from each environment's `domains`
  key in `secrets/k3s-cluster-{prod,staging,testing}.yaml`. Only cluster
  compute, control plane, and the public static site on the shared
  `domains/web` key are shared;
- builds `admin-image` from that environment's checkout with Nix, imports it
  into this node's containerd with `k3s ctr images import`, tags it
  `docker.io/library/admin-app:<revision>`, and updates the Deployment's
  image reference and checkout-revision annotation so a new revision rolls the
  pods and a rollback uses its own immutable image tag.

The admin area serves both surfaces of the autonomous-pentesting service:

| Host | Surface |
| --- | --- |
| `admin.<domain>` | the operator's area |
| `<client-id>.<domain>` | one client's own area |

Both point at one Service, because one application serves both; what separates
them is the `Host` the edge forwards. Each environment is visibly labelled:
Authentik's brand custom CSS renders an `Environment: <env> - <domain>` banner
without changing the domain-scoped brand title used in TOTP labels; the admin
and client portal pages render `Environment: <env>`; and admin-app responses
carry `X-Autopersist-Environment: <env>`. Client identifiers are created after this
is deployed, so the Ingress rule is a one-label wildcard (`*.<domain>`), which
Traefik's Ingress provider turns into a `HostRegexp`. Two consequences:

- The wildcard covers `admin` too. The application decides which surface a
  `Host` belongs to; a host that is neither answers 404.
- Every single-label name under a configured domain that resolves to the edge
  now reaches this application instead of Traefik's 404. Adding a hostname is
  not free any more.

Hostnames remain data: the Ingress files are rendered from `web_domains` in
SOPS, so no repository holds a domain literal for this host.

The edge needs no change for this. It already serves one certificate covering
each apex *and* its wildcard, and its catch-all vhost forwards an unknown
`Host` to the cluster unchanged (see `docs/dns01-multi-domain.md`).

### Authentication

Both surfaces authenticate through **Authentik**, served at the single canonical
`auth.<primary-domain>` host (the first domain in `web_domains`). Every
configured admin/client hostname redirects to that one issuer, so there is one
Authentik session cookie instead of one per apex. The application stores no
password, TOTP seed, or local login form.

The Authentik blueprint in the service repository's
`deploy/render-authentik-manifests.sh` declares:

- the confidential OIDC provider/application `admin-app` with PKCE on the
  canonical `https://auth.<primary-domain>/application/o/admin-app/` issuer, and
  exactly the `admin.<domain>` and `<client-id>.<domain>` redirect URIs for
  each configured web domain;
- a password + TOTP authentication flow that forces TOTP enrolment on first
  sign-in and validates TOTP again after enrolment so `amr` contains both `pwd`
  and `mfa`; the Authentik admin UI uses the same TOTP requirement;
- group `autopersist-clients` and service account `admin-app-sync` with only
  the user/session permissions the admin-app needs to provision and revoke
  client accounts;
- direct authority mapping: `admin.<domain>` requires group
  `authentik Admins`; `<client-id>.<domain>` requires username equal to the
  host's client id and group `autopersist-clients`.

Each environment's Authentik database is PostgreSQL 16 on its own
Longhorn-replicated `data-authentik-postgresql-0` PVC; its server, worker, and
admin-app data also use namespaced Longhorn PVCs and are not pinned to a host.
A daily CronJob writes a compressed `pg_dump` to each environment's
`authentik-backup` Longhorn PVC; `docs/backup.md` covers what is replicated,
what is mirrored to the NAS, and the restore path.
The shared k3s token, encryption config, public site domain list, and GitHub
deploy key live in `secrets/k3s-cluster.yaml`; each environment's Authentik
secrets and domain live in `secrets/k3s-cluster-{prod,staging,testing}.yaml`.
The Authentik operator account is fixed as username `admin` in group
`authentik Admins` (not stored in SOPS). All of these are handed to the
runtime sync as files; they are never embedded in Nix expressions or
command-line arguments. Longhorn's `storage-over-provisioning-percentage` is 150 so the
three environments' declared PVCs fit within the two 12 GiB replica stores
while each volume keeps two replicas. After rollout, every environment
completed the full live password + TOTP OIDC login flow, and fresh internet.nl
website tests reported 100% for all three domains.

The Authentik Ingress carries `traefik.ingress.kubernetes.io/router.priority:
"100"` while the admin-app wildcard carries `"10"`, so the exact
`auth.<domain>` host wins over the one-label `HostRegexp` generated for
`*.<domain>`.

### Sandbox provider provisioning and PackML lifecycle

The host-side `autopersist-provisioner.service` (defined in `autopersist.nix`,
listening on the Nebula mesh at `100.64.0.21/22:8790`) provisions client
sandboxes with the selected hosting-provider credential. It uses the
package paths `pkgs.python3`, `pkgs.openssh`, `pkgs.nixos-anywhere`,
`pkgs.nixos-rebuild`, `pkgs.nix`, `pkgs.hcloud`, `pkgs.systemd`, and
`pkgs.coreutils`; no `/run/current-system` binary paths are hardcoded.

Deployment-wide provider configuration lives encrypted in
`secrets/k3s-autopersist-providers-testing.json` (testing only) with the
provider token, provider defaults (`fsn1`, `cx23`, `ubuntu-24.04`), the
fixed operator authorized keys, and the provisioner control SSH key. No
client id, server id, public address, or customer SSH key is stored in
SOPS: those live in the admin-app SQLite database and the per-client
Hetzner server created at provisioning time. The provisioner control
token is the `autopersist/provisioner_token` key in
`secrets/k3s-cluster.yaml`.

`deploy/sync-runtime.sh` hands the testing provider file to the
`admin-app-providers` Secret, copies the provisioner and target flake
(`deploy/provisioner/`) into `/persist/srv/autopersist/runtime/`, and
restarts the service only when its source hash changes. Provisioning
creates a temporary provider SSH key and VM, runs `nixos-anywhere`, installs
the control/operator/customer keys, pushes the configuration with
`nixos-rebuild switch --target-host`, and deletes the temporary key. The
target layout is p1 BIOS boot, p2 ESP, p3 unencrypted ext4 root, p4 raw
data; the first client unlock formats p4 as LUKS2, mounts `/mnt`, and
subsequent unlocks verify the passphrase without storing it.

Runtime state follows the PackML names (`STOPPED`, `RESETTING`, `IDLE`,
`STARTING`, `EXECUTE`, `STOPPING`, `ABORTED`, hold/suspend states) with
asynchronous start/stop/unlock workers and auto-refreshing admin/client
pages while a transition is active. Stop uses SSH `systemctl poweroff`
after unmounting `/mnt`, closing LUKS and syncing; the provider hard
poweroff is only a fallback, because it corrupts the vfat ESP and can
leave GRUB without a config.

Hetzner's routed IPv6 `/64` is turned into a static `::1/64` address and
`fe80::1` default route in the generated target `ipv6.nix`, so both IPv4
and IPv6 are stored and shown in the admin/client UI. When the sandbox is
running and unlocked, both UI surfaces show the IPv4/IPv6 SSH endpoints. The
ARTEX WebUI stays bound to loopback inside the sandbox and is reached through
the portal's authenticated proxy at `https://artex-<client-id>.<domain>/`:
the admin page exposes an operator link and a per-client checkbox that allows
or denies the client's link. The portal shares its signed-in session cookie
across the environment's `.<domain>` subdomains, proxies to ARTEX over a
short-lived SSH tunnel, and injects a portal-derived ARTEX session token into
the HTML so clients and operators never see a second ARTEX login screen.

ARTEX itself is a native NixOS service built from the pinned
`e7cd9853cfc13092f7f2ce0f11830bb70baab6af` ARTEX revision (read-only deploy
key in `secrets/k3s-cluster.yaml` under `artex/deploy_key`). PostgreSQL
(`/mnt/artex/postgres`), ARTEX data (`/mnt/artex/data`) and keys
(`/mnt/artex/keys`) live on the encrypted `/mnt` disk. `postgresql.service`,
`postgresql-setup.service`, `postgresql.target` and `artex.service` require
`/mnt` to be mounted; ARTEX additionally requires `/mnt/artex/.ready`. The
unlock flow creates and chowns those directories, touches the marker and starts
PostgreSQL then ARTEX, waiting for the HTTP health check. Stop stops ARTEX and
PostgreSQL before unmounting and powering off. On first unlock with no ARTEX
password set, the provisioner reads the one-time setup token from the ARTEX
service journal (without logging it) and initializes ARTEX with the
portal-derived password; later unlocks verify that password still logs in. The
setup token and password are never stored or logged.

PentAGI is added as a pinned OCI-containers stack (`pentagi`, `pgvector`,
`scraper`) generated from `deploy/provisioner/target/pentagi-compose.yml` with
compose2nix 0.3.5. Its images are pinned by digest; Docker's data-root and all
container state (`/mnt/pentagi/docker`, `data`, `ssl`, `ollama`, `postgres`,
`scraper-ssl`) live on the encrypted `/mnt` disk. Docker, the PentAGI root
target, every container unit and the pgvector readiness waiter require `/mnt`
and `/mnt/pentagi/.ready`; unlock starts Docker then
`docker-compose-pentagi-root.target`, and stop tears the stack down and stops
Docker before unmounting `/mnt`. Runtime env files are generated on first
unlock from the control key and client id, and the PentAGI admin password is
set to the portal-derived value. The portal proxies
`https://pentagi-<client-id>.<domain>/` and
`https://artex-<client-id>.<domain>/`, with a separate per-client checkbox for
each WebUI; the PentAGI session cookie is kept server-side in the portal proxy
and injected upstream so the browser never receives the large cookie. The first
unlock pulls the pinned images (~6 GB) into the encrypted Docker data-root and
can take a few minutes.

### Checking it

```bash
# the manifests k3s will apply
sudo cat /var/lib/rancher/k3s/server/manifests/admin-app-ingress.yaml
sudo cat /var/lib/rancher/k3s/server/manifests/authentik-ingress.yaml
sudo kubectl -n admin get deploy,svc,ingress
sudo kubectl -n authentik get deploy,statefulset,svc,ingress,pvc
sudo kubectl -n authentik get cronjob
# Authentik is ready when the server probe and the public host answer, and the
# custom blueprint has applied without error.
curl -sS  https://auth.<primary-domain>/-/health/ready/
curl -sSI https://auth.<primary-domain>/application/o/admin-app/.well-known/openid-configuration
sudo kubectl -n authentik logs deploy/authentik-worker | tail -50
# Unauthenticated admin/client requests redirect to Authentik; healthz stays 200.
curl -sSI https://admin.<domain>/
curl -sSI https://<32-hex-id>.<domain>/
curl -sS  https://admin.<domain>/healthz   # 200 ok

# High availability / replication state
sudo kubectl get nodes,storageclass
sudo kubectl -n longhorn-system get nodes.longhorn.io,volumes.longhorn.io
sudo systemctl list-timers | grep k3s-etcd-snapshot
sudo ETCDCTL_API=3 etcdctl --endpoints=https://100.64.0.20:2379 \
  --cacert=/run/secrets/etcd_ca_crt \
  --cert=/run/secrets/etcd_s_k3s_tau_crt \
  --key=/run/secrets/etcd_s_k3s_tau_key endpoint health
```
