# Tax portal foundation: deployment blocked (sanitized incident record)

Recorded by `p0-tax-portal-foundation` (segment `s1`) on 2026-12-31. No secret
values, domains or document contents are included.

The foundation code, decision record, deployment profile and acceptance checks
are delivered and pass a real targeted NixOS eval of the exact affected prod
k3s hosts (`s-k3s-sigma-prod`, `s-k3s-tau-prod`). The live deployment of the
portal onto a k3s cluster cannot be performed or verified in the current world
state: no k3s cluster can accept the manifest.

## What is blocked

1. **Production k3s API is down.** `k3s.service` on `s-k3s-sigma-prod` is in
   `activating` (crash loop, 5,924 restarts at probe time) and the local API
   server refuses connections, so `k3s kubectl` cannot apply or
   server-dry-run the portal manifest. This matches the earlier recorded
   external-etcd quorum loss (`etcdserver: no leader`).
2. **Preprod does not run the context platform.** The running `s-k3s-sigma`
   generation is the 2026-12-23 build, has no tax-portal unit in
   `/run/current-system`, no `/var/lib/rancher/k3s/server/manifests/contexts`
   directory, and `kubectl get namespace ctx-business` returns NotFound, so
   the business context cannot be deployed there either.
3. **No deploy target accepts the workload.** The host generations running on
   the affected clusters predate this change and cannot be activated from this
   segment (no cluster API, no reachable k3s datastore); the operator-side
   rollout is a separate queued task (`p0-tax-portal-rollout`).

## Probes actually run (verbatim)

```
$ timeout 60 ssh -o BatchMode=yes -o ConnectTimeout=8 deadbeef@192.168.1.98 'sudo -n vm-exec s-k3s-sigma-prod /bin/sh -c "systemctl is-active k3s.service; systemctl show k3s.service -p NRestarts"'
activating
NRestarts=5924

$ timeout 60 ssh -o BatchMode=yes -o ConnectTimeout=8 deadbeef@192.168.1.98 'sudo -n vm-exec s-k3s-sigma-prod /bin/sh -c "k3s kubectl get namespace ctx-business --no-headers 2>&1 | head -2; k3s kubectl apply --dry-run=server -f - 2>&1 | head -3"'
E1231 16:20:44.765192 2215591 memcache.go:265] "Unhandled Error" err="couldn't get current server API group list: Get \"https://127.0.0.1:6443/api?timeout=32s\": dial tcp 127.0.0.1:6443: connect: connection refused"
error: no objects passed to apply

$ timeout 60 ssh -o BatchMode=yes -o ConnectTimeout=8 deadbeef@192.168.1.98 'sudo -n vm-exec s-k3s-sigma /bin/sh -c "readlink -f /run/current-system; k3s kubectl get namespace ctx-business --no-headers 2>&1"'
/nix/store/sf60bby4rv0rzd1rs27mbjgv2ay7ahzy-nixos-system-s-k3s-sigma-26.11.20261223.a70507a
Error from server (NotFound): namespaces "ctx-business" not found

$ timeout 60 ssh -o BatchMode=yes -o ConnectTimeout=8 deadbeef@192.168.1.98 'sudo -n vm-exec s-k3s-sigma /bin/sh -c "ls /run/current-system/etc/systemd/system/ | grep -c tax-portal; ls /var/lib/rancher/k3s/server/manifests/contexts/ 2>&1 | head -3"'
0
ls: cannot access '/var/lib/rancher/k3s/server/manifests/contexts/': No such file or directory
```

## What is delivered and verified locally (not blocked)

- `docs/tax-portal-decision.md` (SFTPGo Community v2.8.0 chosen over
  FileBrowser Quantum, PicoShare, Seafile CE, Paperless-ngx, Nextcloud).
- `profiles/nixos/containers/tax-portal.nix` wired on the prod k3s hosts.
- `bash scripts/check-tax-portal.sh` → PASS (real targeted NixOS eval of the
  exact prod k3s hosts `s-k3s-sigma-prod` and `s-k3s-tau-prod`, 8 manifests
  each, plus the context materializer/preflight hermetic runs).
- `python3 scripts/test-tax-portal.py` → PASS (owner vs accountant scoping,
  OIDC client separation, upload/download/archive/retention, backup/restore,
  anonymous/listing disabled, no secret/document leakage, no breakglass).
- `bash scripts/check-k3s-contexts.sh` → PASS (context platform unchanged).

The remaining step is applying the rendered manifests on a live k3s cluster
and proving the runtime behavior; no reachable cluster API exists in the
current world state, which is a world condition, not a repository task.
