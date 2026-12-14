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
| s-k3s-tau | `/var/lib/rancher` (bind of `/persist/var/lib/rancher`) | control-plane datastore, TLS material, rendered manifests, local-path volumes (including the Authentik PostgreSQL data and the `authentik-backup` dump PVC) |
| s-k3s-tau | `/var/vmail` (bind of `/persist/var/vmail`) | maildirs |
| s-k3s-sigma | `/var/lib/rancher` (same pattern) | the agent's local-path volumes |

The local-path volumes include the Authentik PostgreSQL state. Copying the
live PostgreSQL files is not a consistent database backup, so the
`authentik-postgresql-dump` CronJob also writes a compressed `pg_dump`
(`authentik-<timestamp>.sql.gz`) to the `authentik-backup` PVC at 02:00 UTC
daily and keeps 14 days. That dump is inside the copied `k3s-storage` tree.

k3s uses the SQLite (kine) datastore, so it is not etcd:

- `k3s etcd-snapshot save` answers `etcd datastore disabled`;
- a plain rsync of a live `state.db` plus its `-wal` is not a consistent copy.

The `k3s-db-snapshot` timer (k3s profile, server role) therefore writes
`/var/lib/rancher/k3s/server/db/snapshots/state-<timestamp>.db` with SQLite's
backup API, and keeps two weeks of them. The host snapshot excludes the live
`state.db*` files and includes those snapshots.

## What is copied and where

On `s-tau` and `s-sigma`, `nas-backup.timer` runs the `nas-backup.service` unit
at 03:20 (plus a random delay, `Persistent=true`):

```
/mnt/nas/private/backups/k3s/s-k3s-tau/k3s-server     <- server/ (minus live state.db*)
/mnt/nas/private/backups/k3s/s-k3s-tau/k3s-storage    <- local-path volumes
/mnt/nas/private/backups/k3s/s-k3s-tau/mail           <- /var/vmail
/mnt/nas/private/backups/k3s/s-k3s-sigma/k3s-storage  <- local-path volumes
```

Behaviour worth knowing:

- `RequiresMountsFor` pulls the CIFS automount in; if the NAS is down the unit
  fails and shows up in `systemctl --failed` instead of writing into an empty
  mountpoint.
- Each source has its own target directory and its own `--delete`, guarded by
  `[ -d "$path" ]`. A source that fails to appear (bad mount, renamed VM) never
  lets rsync empty the backup.
- `-rltH --numeric-ids`, not `-aHAX`: the target is CIFS, which has no xattrs and
  no POSIX ACLs. Copying content, mtimes and hard links is what a restore needs.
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

The cluster is declarative: Deployments, Services, Ingresses and ConfigMaps are
rendered from `nixos/virtual-machine/nixos-shell-vm/s-k3s-tau/{pages,ingress}.nix`
at boot. A restore is therefore:

1. rebuild the guest from the repository (it comes back as an empty cluster with
   the declared objects);
2. stop the guest;
3. copy the persisted directories back into the host's
   `/persist/vm-persists/s-k3s-tau/` (mail, storage, and `k3s-server` if the
   dynamic objects matter — the SQLite snapshot to restore from is
   `k3s-server/db/snapshots/state-<timestamp>.db`, restored *as* `db/state.db`);
4. start the guest and check `k3s kubectl get nodes,pods -A`.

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
2. find the newest dump under
   `/var/lib/rancher/k3s/storage/pvc-*_authentik_authentik-backup_*/authentik-*.sql.gz`
   in the restored guest;
3. stop or scale down `authentik-server`/`authentik-worker`, load the dump with
   `gunzip -c <dump> | kubectl -n authentik exec -i deploy/authentik-postgresql -- psql -U authentik -d authentik`,
   then scale the pods back up. Restore the database before accepting logins so
   OIDC clients and blueprints match what users expect.

## What this does not cover

- **Container images and the k3s binary tree** (`agent/`, `data/`): reproducible;
  a restored node re-pulls them.
- **The NAS itself**: this is a single copy. The NAS is a different machine with
  its own redundancy, but nothing takes a second, offline copy. If the mail and
  the volumes matter beyond that, add an external/offsite copy of
  `/mnt/nas/private/backups/k3s` (or restic to object storage) as a separate
  step; it was deliberately not folded into this host-side job.
- **Live filesystem copies of PostgreSQL**: the daily pg_dump is the recovery
  point for Authentik's database; the raw PVC copy alone is crash-consistent
  filesystem state, not a logical database backup.

## Can the cluster start without the s-tau host, or after wiping `/persist`?

**Without s-tau: no, not without moving the VM.** The control-plane guest
`s-k3s-tau` is started by s-tau only (`nixos/server/s-tau/nixos-shell-servers/servers.nix`
lists it in `startOnBootInstances`) and its single persistent directory is on
s-tau (`/persist/vm-persists/s-k3s-tau`). The agent `s-k3s-sigma` starts on
s-sigma, but it dials the control plane at `https://100.64.0.21:6443` — the mesh
address of the s-k3s-tau guest — so with s-tau down there is neither a server to
join nor a route to that address. Removing `/persist` does not change that; it
only empties the datastore on a machine that is running the VM.

To bring the control plane up on a host that *is* running, add `s-k3s-tau` to
that host's `startOnBootInstances` and provide its state directory there. The
guest keeps its mesh address because the nebula identity comes from its SOPS
document, not from the host.

**Wiping the whole persist directory also removes the guest's SOPS identity.**
The age key lives inside that same share:
`/persist/vm-persists/s-k3s-tau/root/.config/sops/age/keys.txt`. Without it
sops-nix installs nothing on the guest: no nebula certificate, no
`k3s-cluster-token`, no `web_domains`, no admin-app or authentik secrets — a VM
that boots healthy but cannot join, render manifests or serve a host. Keep that
file when wiping anything else, or provision a replacement: the repository's own
admin identity can decrypt `secrets/s-k3s-tau.yaml`, so add the new public key to
`.sops.yaml` recipients for that file, re-encrypt, and place the matching private
key at the path above before the guest starts.

**With the age key intact and an empty datastore, the cluster does rebuild
itself from the configuration**: k3s bootstraps a fresh SQLite datastore, the
fixed `k3s-cluster-token` in `secrets/k3s-cluster.yaml` lets the agent rejoin,
and every workload is declared (`services.k3s.manifests.*`, plus the
systemd-rendered Ingress and Secret manifests and the imported images), so it is
re-applied on boot.

What is **not** rebuilt and has to come back from the NAS copy (or is lost):

| path under the guest's `/persist` | what it is | consequence |
| --- | --- | --- |
| `var/lib/rancher/k3s/server/db` | kine SQLite datastore | rebuilt empty; current manifests re-apply, runtime history is gone |
| `var/lib/rancher/k3s/storage` | local-path volumes | admin-app client/session/audit SQLite is gone |
| `var/vmail` | maildirs | mail that was not copied to the NAS is gone |
| `var/lib/mail/tls` | self-signed mail certificate | **regenerated ⇒ new SPKI ⇒ the DANE TLSA pin breaks until DNS is updated** |

The NAS copies are under `/mnt/nas/private/backups/k3s/<guest>/…` (formatting
above); restoring the `k3s-server` and `k3s-storage` directories before boot
brings the cluster back with its state. The mail certificate is the one item
whose loss is visible from outside: the TLSA record in `config/dns-records.txt`
of the website repository pins that leaf's SPKI.
