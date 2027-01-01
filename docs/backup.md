# Backup: what is copied, where, and how to restore it

## The shape of the problem

The cluster guests are impermanent: their root filesystem is rebuilt from the
image on every start. Only `/persist` survives, and a guest's `/persist` is a
subdirectory of its host's `/persist/vm-persists/<guest>`. Everything worth
keeping therefore has to move onto that share, and once it is there a host-side
copy needs no SSH, no guest credentials and no second NAS password.

So the backup has two halves:

1. **Persistence** — put the data on `/persist` (bind mount on the fixed path,
   because dovecot and k3s both spell the old path out).
2. **Snapshot** — `local.backup.nasMirror` (profile `nixos.backup.nas-mirror`)
   rsyncs the persisted directories from the host to the NAS once a day.

## What is persisted

| Guest | Path | Why |
| --- | --- | --- |
| s-k3s-tau | `/var/lib/rancher` (bind of `/persist/var/lib/rancher`) | control-plane TLS/credential material, rendered manifests, and daily etcd snapshots (`k3s/server/db/snapshots/etcd-*.db`) |
| s-k3s-tau | `/var/vmail` (bind of `/persist/var/vmail`) | maildirs |
| s-k3s-tau, s-k3s-sigma | `/persist-state` (state disk, host `state.qcow2`) | the etcd member data (`/persist-state/etcd`), the Longhorn replica store (`/persist-state/longhorn.img`), and the containerd image store |
| s-k3s-sigma | `/var/lib/rancher` (share of host `/persist/vm-persists/s-k3s-sigma/var/lib/rancher`) | control-plane TLS/credential material, rendered manifests, and daily etcd snapshots |
| s-k3s-sigma-prod, s-k3s-tau-prod | `/var/lib/rancher` | production control-plane credentials/manifests and its own daily etcd snapshots |
| s-delta | `/var/lib/etcd` (persisted under `/persist/var/lib/etcd`) | preprod cluster's third external etcd member |
| s-delta | `/persist/var/lib/etcd-prod` | production cluster's third external etcd member (separate ports `12379/12380`) |
| s-delta | `/persist/var/lib/etcd-testing` | testing cluster's third external etcd member (separate ports `13379/13380`) |

Each external-etcd cluster (`prod`, `preprod`, `testing`) has its own
three-member etcd cluster and SOPS document. On each k3s server the
`k3s-etcd-snapshot` timer writes a consistent `etcdctl snapshot save` file
`/var/lib/rancher/k3s/server/db/snapshots/etcd-<host>-<timestamp>.db` daily and
keeps two weeks; it tries each member of that server's cluster in turn. Those
snapshots are inside the persisted `k3s/server` tree copied to the NAS for
both shared servers (`s-k3s-sigma`, `s-k3s-tau`) and both production servers
(`s-k3s-sigma-prod`, `s-k3s-tau-prod`).

Application PVCs no longer use `local-path`: every environment's
(`prod`, `staging`, `testing`) admin-app data, Authentik PostgreSQL, media,
and `authentik-backup` dump PVCs use Longhorn, whose two replicas live in
`/persist-state/longhorn.img` on the two k3s VMs. That provides two live copies
across the VMs, not a host-side NAS copy: `/persist-state/state.qcow2` is a
running block device in the guest and is not rsynced live. The daily
`authentik-postgresql-dump` CronJob writes compressed `pg_dump` files
(`authentik-*.sql.gz`) to the `authentik-backup` Longhorn PVC (replicated across
both VMs); it is not in the NAS mirror unless a Longhorn backup target is
configured. The `s-k3s-sigma/k3s-storage` source is used by the accounting NAS
spool: admin-app is pinned to `s-k3s-sigma`, writes under
`/var/lib/accounting-nas/autopersist/accounting`, and `s-sigma`'s
`nas-backup` copies that tree to the NAS. The old `s-k3s-tau/k3s-storage`
local-path source has been removed after the Longhorn migration.

## What is copied and where

On `s-tau` and `s-sigma`, `nas-backup.timer` runs the `nas-backup.service` unit
at 03:20 (plus a random delay, `Persistent=true`):

```
/mnt/nas/private/backups/k3s/s-k3s-tau/k3s-server        <- server/ including db/snapshots/etcd-*.db
/mnt/nas/private/backups/k3s/s-k3s-tau-prod/k3s-server   <- prod server + prod etcd snapshots
/mnt/nas/private/backups/k3s/s-k3s-tau/mail              <- /var/vmail
/mnt/nas/private/backups/k3s/s-k3s-sigma/k3s-server      <- shared server + etcd snapshots
/mnt/nas/private/backups/k3s/s-k3s-sigma-prod/k3s-server <- prod server + prod etcd snapshots
/mnt/nas/private/backups/k3s/s-k3s-sigma/k3s-storage     <- accounting NAS spool (autopersist/accounting)
```

### Offsite encrypted etcd snapshot copy

In addition to the NAS mirror, `s-sigma` and `s-tau` push encrypted copies of
their etcd snapshots to the offsite VPS `s-gamma` (`100.64.0.15`, Hetzner/
TransIP-side VPS outside the home rack):

```
/persist/offsite-backups/k3s/s-k3s-sigma-snapshots/      <- shared cluster snapshots (age .age files)
/persist/offsite-backups/k3s/s-k3s-sigma-prod-snapshots/ <- prod cluster snapshots
/persist/offsite-backups/k3s/s-k3s-tau-snapshots/        <- shared cluster snapshots
/persist/offsite-backups/k3s/s-k3s-tau-prod-snapshots/   <- prod cluster snapshots
```

- `offsite-backup.timer` on `s-sigma`/`s-tau` runs at 03:45 after the daily
  etcd snapshot and NAS mirror. Each `etcd-*.db` is encrypted with `age` to the
  operator recipients in `secrets/offsite-backup.yaml` before pushing.
- `offsite-rsyncd.service` on `s-gamma` binds only to the Nebula mesh address
  `100.64.0.15:48730` and requires the dedicated SOPS rsync password. It only
  receives ciphertext; restoring requires an operator age identity.

Behaviour worth knowing:

- `RequiresMountsFor` pulls the NFS automount in; if the NAS is down the unit
  fails and shows up in `systemctl --failed` instead of writing into an empty
  mountpoint. The export is the dedicated `k3s-backup` share, restricted to
  `s-sigma` and `s-tau` and squashed to the dedicated NAS backup account; `Public`,
  `homes` and `Container` are not exported over NFS.
- Each source has its own target directory and its own `--delete`, guarded by
  `[ -d "$path" ]`. A source that fails to appear (bad mount, renamed VM) never
  lets rsync empty the backup.
- `-rltpH --numeric-ids`: content, permissions, mtimes, symlinks and hard links
  are preserved on NFS; ownership is mapped to the NAS backup account by the server-side
  all-squash export.
- A lock file in `/run` makes an overlapping run a no-op.

## Checking it works

```bash
systemctl start nas-backup            # run now (root on s-tau / s-sigma)
systemctl list-timers | grep nas-backup
ls -la /mnt/nas/private/backups/k3s/s-k3s-tau/mail/
journalctl -u nas-backup -n 50
```

A run is successful when the journal ends with `snapshot finished:
/mnt/nas/private/backups/k3s` and `systemctl is-failed nas-backup` is
`inactive`.

## Restoring

The cluster is declarative: Deployments, Services, Ingresses, ServiceAccounts
and ConfigMaps come from the repository; k3s applies the persisted manifests
under `/var/lib/rancher/k3s/server/manifests` (in turn rendered/refreshed by the
`autopersist-sync` timer from the private service repository). A restore is
therefore:

1. rebuild the guest(s) from the repository;
2. stop the relevant guest(s) and restore the persisted directories under
   `/persist/` on their hosts (mail, `k3s-server`, and the VM
   `/persist-state`/`state.qcow2` if the etcd member or Longhorn replica state
   must be preserved — the per-VM `state.qcow2` is not in the NAS copy);
3. restart the k3s guests and check `k3s kubectl get nodes,pods -A` and
   `k3s kubectl -n longhorn-system get volumes.longhorn.io`.

The external etcd datastore can be restored from an `etcd-<host>-<timestamp>.db`
snapshot under `k3s-server/db/snapshots` before the k3s servers start. For
production, use the prod member names/ports from
`profiles/nixos/containers/k3s-clusters.nix` and the matching token:

```bash
# on a workstation/server with etcdutl; restore to a scratch data dir first
etcdutl snapshot restore etcd-s-k3s-sigma-prod-<timestamp>.db \
  --data-dir /persist/var/lib/etcd-prod-restore \
  --name s-k3s-sigma-prod \
  --initial-cluster s-delta-prod=https://100.67.0.20:12380,s-k3s-sigma-prod=https://100.67.0.23:2380,s-k3s-tau-prod=https://100.67.0.24:2380 \
  --initial-cluster-token autopersist-etcd-prod \
  --initial-advertise-peer-urls https://100.67.0.23:2380
```

For the preprod cluster the same procedure uses
`secrets/etcd-preprod-cluster.yaml` member names `s-delta`, `s-k3s-tau`,
`s-k3s-sigma`, ports `2379/2380` and token `autopersist-etcd-preprod`:

```bash
etcdutl snapshot restore etcd-s-k3s-tau-<timestamp>.db \
  --data-dir /persist-state/etcd-restore \
  --name s-k3s-tau \
  --initial-cluster s-delta=https://100.66.0.20:2380,s-k3s-tau=https://100.66.0.21:2380,s-k3s-sigma=https://100.66.0.22:2380 \
  --initial-cluster-token autopersist-etcd-preprod \
  --initial-advertise-peer-urls https://100.66.0.21:2380
```

For the testing cluster use `secrets/etcd-testing-cluster.yaml`, members
`s-delta-testing` (`100.68.0.20:13380`), `s-k3s-sigma-testing`
(`100.68.0.21:2380`) and `s-k3s-tau-testing` (`100.68.0.22:2380`) with token
`autopersist-etcd-testing`.

Then replace the external member's data dir with the restored directory on
every member before starting the servers. The daily PostgreSQL dump remains a
logical restore path for Authentik's schema.

### Prod restore verification

Verify the restore path before relying on it (never on the only copy of a
snapshot):

1. Run `scripts/test-etcd-restore.sh` on a host with `etcd`/`etcdutl`; it
   performs a hermetic snapshot save + restore + key read-back using the same
   commands as the restore procedure.
2. On `s-tau`/`s-sigma`, check that the newest prod snapshot is present in
   the NAS mirror (`/mnt/nas/private/backups/k3s/s-k3s-sigma-prod/k3s-server/db/snapshots/`
   or `s-k3s-tau-prod`), has mtime today, and `etcdctl snapshot status` reports
   a non-zero revision/hash.
3. If the NAS copy is unavailable, fetch the encrypted offsite copy from
   `s-gamma:/persist/offsite-backups/k3s/s-k3s-sigma-prod-snapshots/` (or the
   `s-k3s-tau-prod-snapshots` directory) and decrypt with an operator age key:
   `age -d -i ~/.config/sops/age/keys.txt -o snapshot.db <file>.db.age`.
4. Restore a copy into a scratch dir with `etcdutl snapshot restore` using the
   prod cluster config above, start a throwaway etcd bound to loopback on
   alternate ports (`22379/22380`) with `--force-new-cluster`, and verify
   `etcdctl endpoint health` plus `get / --prefix --keys-only` returns the
   expected cluster keys before deleting the scratch dir.
5. Record the snapshot filename, timestamp, and verification result in the
   change/audit record without printing secret values.

## First deployment of the mail move

The bind mount hides whatever is at `/var/vmail` today, so seed the persisted
spool first, while the old path is still the live one, and again immediately
before the rebuild (mail delivered in between lands on the old root):

```bash
ssh deadbeef@<mail-guest>
sudo install -d -m 0750 -o virtualMail -g virtualMail /persist/var/vmail
sudo rsync -aHAX /var/vmail/ /persist/var/vmail/
```

Then deploy. `systemctl is-active var-vmail.mount` confirms the bind, and the
next `nas-backup` run picks the spool up.

To restore the Authentik database after restoring the volume tree:

1. start the cluster without depending on Authentik's application schema being
   current (the server runs migrations on start);
2. mount the Longhorn `authentik-backup` PVC (or restore its Longhorn volume)
   and find the newest dump at `/backup/authentik-*.sql.gz`;
3. stop or scale down `authentik-server`/`authentik-worker`, load the dump with
   `gunzip -c <dump> | kubectl -n authentik exec -i deploy/authentik-postgresql -- psql -U authentik -d authentik`,
   then scale the pods back up. Restore the database before accepting logins so
   OIDC clients and blueprints match what users expect.

## Current deployment and verification status

Checked in this change: `scripts/check-k3s-clusters.sh` evaluates the prod and
shared/preprod-testing k3s/etcd configs and verifies roles, three-member etcd
topologies, separate prod s-delta ports/secrets/data dir, snapshot timers, NAS
source wiring and the offsite target/push wiring; `scripts/test-etcd-restore.sh`
runs the hermetic snapshot-save/restore/read-back test; and
`scripts/test-offsite-backup.sh` runs the hermetic age-encrypt + authenticated
rsync push + decrypt read-back test. Live activation of the new prod
server/etcd and offsite units, the first live NAS/offsite snapshot landing, and
a live restore drill against a copy of the NAS/offsite snapshot are operator
deployment steps recorded here rather than executed by this change.

## What this does not cover

- **Container images and the k3s binary tree** (`agent/`, `data/`): reproducible;
  a restored node re-pulls them.
- **The NAS itself**: mail and Longhorn volume data still have only the single
  NAS copy; the offsite receiver covers encrypted etcd snapshots (shared and
  prod), not the full NAS tree or mail spool. Extend the offsite push sources
  if those need a second offsite copy.
- **Live filesystem copies of PostgreSQL**: the daily pg_dump is the recovery
  point for Authentik's database; the raw PVC copy alone is crash-consistent
  filesystem state, not a logical database backup.

## Can the cluster start without one host, or after wiping `/persist`?

**Without one k3s VM host: degraded, with a fixed dependency on s-sigma for
admin-app.** Both k3s guests are control-plane servers and etcd members; the
third member is on the always-on `s-delta`. Losing `s-tau` (and therefore
`s-k3s-tau`) leaves quorum on `s-k3s-sigma` + `s-delta`, and workloads using
Longhorn volumes can run on `s-k3s-sigma` from its local replica. Losing
`s-sigma` leaves `s-k3s-tau` + `s-delta` in quorum, but admin-app is pinned to
`s-k3s-sigma` for the accounting NAS spool, so the admin portal and accounting
NAS-sync stay unavailable until `s-sigma` returns; other workloads can
reschedule to `s-k3s-tau`. `s-delta` is the public edge: losing it leaves the
cluster control plane with two etcd voters (tau + sigma) but removes public
ingress until the edge returns.

The VMs' `/persist-state` disks (`state.qcow2` under the host's
`/persist/vm-persists/<guest>/`) are host-local and not in the NAS mirror; the
two Longhorn replicas provide survival across one VM loss, and the external
etcd quorum survives one voter loss. A complete loss of both VM state disks
would still lose application data; configure a Longhorn backup target if an
off-host application backup is required.

**What is still host-local.** Each guest's SOPS age identity lives inside its
host's `/persist/vm-persists/<guest>/root/.config/sops/age/keys.txt` (seed it
from the host's sops-seeded identity before first boot, as in the s-k3s-tau
README). Wiping that share without restoring the age key leaves a VM that boots
healthy but cannot decrypt the `secrets/k3s-cluster*.yaml` documents or
`secrets/s-k3s-tau.yaml`; provision a replacement public key in `.sops.yaml`
and place the matching private key back at that path before starting the guest.

**Wiping the whole persist directory also removes the guest's SOPS identity.**
The age key lives inside that same share:
`/persist/vm-persists/s-k3s-tau/root/.config/sops/age/keys.txt`. Without it
sops-nix installs nothing on the guest: no nebula certificate, no
`k3s-cluster-token`, no web-domain list, no admin-app or authentik secrets — a
VM that boots healthy but cannot join, render manifests or serve a host. Keep
that file when wiping anything else, or provision a replacement: the
repository's own admin identity can decrypt the `secrets/k3s-cluster*.yaml`
documents and `secrets/s-k3s-tau.yaml`, so add the new public key to `.sops.yaml`
recipients for those files, re-encrypt, and place the matching private key at
the path above before the guest starts.

**With the age key intact and a fresh etcd cluster, the cluster rebuilds its
declarative objects from the configuration**: k3s servers connect to the
external etcd over mutual TLS, the fixed `k3s/token` key in
`secrets/k3s-cluster.yaml` authenticates join, and the `autopersist-sync`
timer/value renders the service manifests and images on boot.

What is **not** rebuilt and has to come back from the NAS copy (or is lost):

| path under the guest's `/persist` or `/persist-state` | what it is | consequence |
| --- | --- | --- |
| `var/lib/rancher/k3s/server/db/snapshots` | periodic etcd snapshots | the etcd datastore lives in external etcd (and on the VM state disk); snapshots are the logical restore point |
| `/persist-state/longhorn.img` | Longhorn replicas for app PVCs | admin-app client/session/audit SQLite, Authentik PostgreSQL and media are lost if both Longhorn replicas are lost |
| `var/vmail` | maildirs | mail that was not copied to the NAS is gone |
| `var/lib/mail/tls` | self-signed mail certificate | **regenerated ⇒ new SPKI ⇒ the DANE TLSA pin breaks until DNS is updated** |

The NAS copies are under `/mnt/nas/private/backups/k3s/<guest>/…` (formatting
above); restoring `k3s-server` and mail before boot brings those items back.
The mail certificate is the one item whose loss is visible from outside: the
TLSA record in `config/dns-records.txt` of the website repository pins that
leaf's SPKI.
