# k3s preprod/testing recovery: remaining blocker record (sanitized)

Segment `s3` of `p0-k3s-prod-preprod-overlay-context-recovery`. No secret
values, public addresses or protected prod-network paths are included.

## What is already committed (not blocked)

- `99b15dd6` flatten per-context k3s manifests so k3s Addon basenames do not
  collide (`contexts/<ns>-<suffix>.yaml`, fail-closed on collision).
- `2aed344f` `k3s-context-legacy-addon-cleanup.service` removes the 13 stale
  suffix-named Addon objects pointing at the pre-flatten paths.
- Sanitized evidence in `docs/k3s-overlay-context-recovery-2027-01-02.md`.

`bash scripts/check-k3s-contexts.sh` and `bash scripts/check-k3s-clusters.sh`
both pass on this tree.

## World blocker: etcd cannot hold quorum on disk-full / overload

Both trust-zone etcd clusters lose raft leadership under disk-full and I/O
overload. The declarative layer is done; recovery needs operator action on the
hypervisors (free/resize the disk and an etcd recovery) that this segment must
not guess at.

### Probe: preprod `s-k3s-tau` persistent disk is 100% full

```
$ (qga) /run/current-system/sw/bin/df -h /persist-state
Filesystem      Size  Used Avail Use% Mounted on
/dev/vdb         20G   20G     0 100% /persist-state

$ (qga) /run/current-system/sw/bin/systemctl is-active k3s.service etcd.service
activating

$ (qga) journalctl -u etcd.service -n 2
... bbolt: write /persist-state/etcd/member/snap/db: no space left on device
... etcd.service: Failed to start etcd key-value store.
```

`/persist-state` holds a fixed 12G `longhorn.img` (`isTau` storage node) plus
7G k3s containerd and 562M etcd on a 20G disk. The VM manager only runs
`qemu-img create` at `PERSISTENT_DISK_SIZE` and does not grow an existing
`state.qcow2`, so raising `storageSize` does not enlarge the live disk.

### Probe: testing etcd loses leadership under longhorn load

```
$ (qga) etcdctl --endpoints=https://100.68.0.20:13379 ... endpoint status -w simple
... etcdserver: no leader

$ (qga) etcd: "leader failed to send out heartbeat on time; took too long,
  leader is overloaded likely from slow disk"

$ (qga) uptime / ps  (s-k3s-tau-testing)
load average 43.58; longhorn-manager 86.8% CPU; etcd 59.2%
```

A single `systemctl restart etcd.service` on `s-k3s-sigma-testing` restored a
leader briefly (k3s `active`, 3 nodes Ready) and then lost quorum again under
the same load. k3s also re-creates the 13 legacy Addon objects after the
cleanup service deletes them, so the `ctx-*` namespace churn can recur until a
clean cluster restart without them.

### Probe: control planes are not stably Ready

```
$ (qga) systemctl is-active k3s.service etcd.service
s-k3s-sigma (preprod): active/active  (intermittent; earlier kubectl ->
  "The connection to the server 127.0.0.1:6443 was refused")
s-k3s-sigma-testing:   activating/active

$ (qga) kubectl get nodes   (preprod, earlier)
s-delta Ready
s-k3s-sigma Ready control-plane
s-k3s-tau NotReady control-plane
```

## Why no workaround exists in this segment

- The 20G `/persist-state` is full from the 12G `longhorn.img` + k3s state;
  the disk is owned by the hypervisor and the manager does not resize an
  existing `state.qcow2`.
- Both etcd clusters are in `no leader` under load; restoring quorum is an
  operator recovery action (etcd restart/repair plus freeing the disk).
- The context-platform addon collision and the stale Addon objects are fixed
  declaratively but cannot make a cluster Ready while its etcd has no leader.

No destructive guess was taken; no protected `prod-network/prod` or
`prod-network/current` path was touched; no prod pin was changed; no secret
value or public address was printed.
