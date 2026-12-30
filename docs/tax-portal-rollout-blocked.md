# Tax portal rollout: blocked (sanitized incident record)

Recorded by `p0-tax-portal-rollout-verification` on 2026-12-30. No secret
values, domains or document contents are included.

## What is blocked

The preprod end-to-end rehearsal and the operator-visible production rollout
of the business-context tax portal (`ctx-business`) cannot be performed or
verified in the current world state:

1. **Production k3s external-etcd has lost quorum.** Two of the three prod
   etcd members are down and the surviving member reports `no leader`, so
   `k3s.service` on `s-k3s-sigma-prod` crash-loops. No production rollout,
   rollback or restore can be verified.
   - `s-k3s-sigma-prod`: etcd `endpoint status` -> `etcdserver: no leader`;
     `systemctl is-active k3s.service` -> `activating`, `NRestarts=151`.
   - `s-tau`: `systemctl is-active s-k3s-tau-prod-vm.service` -> `failed`
     (its new host-generation candidate failed functional health and the
     manager is in `phase: operator-intervention`,
     `lastError: candidate failed and no recovery image exists`),
     `s-delta-prod-vm.service` -> `inactive`.
2. **Preprod does not run the context platform.** The running
   `s-k3s-sigma` generation is the 2026-12-23 build (predates
   `k3s-context-manifests`): `k3s kubectl get namespace ctx-business` ->
   `Error from server (NotFound): namespaces "ctx-business" not found`.
3. **The portal foundation/share code is not integrated on `main`.** It lives
   in sibling task worktrees (foundation commit `2ea238f`, share commit
   `5c7aaef8`) which are still queued/retried; `main` (`da0a12d`) contains no
   `tax-portal` files, so there is nothing to roll out on the target clusters.

## Probes actually run (verbatim)

```
$ timeout 120 ssh -o BatchMode=yes deadbeef@192.168.1.98 'sudo -n vm-exec s-k3s-sigma-prod /bin/sh -c "etcdctl --endpoints=https://100.67.0.20:12379 --cacert=/run/secrets/prod_etcd_ca_crt --cert=/run/secrets/prod_etcd_s_k3s_sigma_prod_crt --key=/run/secrets/prod_etcd_s_k3s_sigma_prod_key --dial-timeout=3s endpoint status 2>&1 | tail -1"'
https://100.67.0.20:12379, 5da14e31b633e1fc, 3.7.5, 3.7.0, 48 MB, 16 MB, 67%, 2.1 GB, false, false, 11, 393800, 393800, etcdserver: no leader, , false

$ timeout 30 ssh -o BatchMode=yes deadbeef@192.168.1.98 'sudo -n vm-exec s-k3s-sigma-prod /bin/sh -c "systemctl is-active k3s.service; systemctl show k3s.service -p NRestarts"'
activating
NRestarts=151

$ timeout 30 ssh -o BatchMode=yes deadbeef@192.168.1.177 'sudo -n systemctl is-active s-k3s-tau-prod-vm.service s-delta-prod-vm.service'
s-tau
failed
inactive

$ timeout 30 ssh -o BatchMode=yes deadbeef@192.168.1.177 'sudo -n vm-status s-k3s-tau-prod 2>&1 | head -30'
{
  "schemaVersion": 1,
  "phase": "operator-intervention",
  "current": null,
  "candidate": null,
  "previous": null,
  "failed": {
    "image": "/nix/store/ml5cpq6lwkdfmhc0wzif1g8bmjk9rfaa-nixos-vm",
    "sourceKind": "host-generation",
    "sourceIdentity": "/nix/store/ml5cpq6lwkdfmhc0wzif1g8bmjk9rfaa-nixos-vm",
    "lockIdentity": null,
    "admittedAt": "2026-12-30T17:16:02Z"
  },
  "lastError": "candidate failed and no recovery image exists",
  "authority": {
    "explicitlyStopped": false,
    "stopReason": null,
    "epoch": 1
  },
  "runnerPid": null
}

$ timeout 60 ssh -o BatchMode=yes deadbeef@192.168.1.98 'sudo -n vm-exec s-k3s-sigma /bin/sh -c "k3s kubectl get namespace ctx-business --no-headers 2>&1; readlink -f /run/current-system"'
Error from server (NotFound): namespaces "ctx-business" not found
/nix/store/sf60bby4rv0rzd1rs27mbjgv2ay7ahzy-nixos-system-s-k3s-sigma-26.11.20261223.a70507a
```

## What was delivered before the block

`scripts/check-tax-portal-rollout.py` (commit `84bad34`) is the rollout gate
and runs the real targeted NixOS host eval of the exact affected hosts
(`s-k3s-sigma` preprod, `s-k3s-sigma-prod` prod); it passes, and against the
integrated foundation tree it also verifies the rendered business-context
portal workload and passes `k3s-tax-portal.py --selftest`. The preprod
rehearsal / production rollout itself remains blocked until the operator
repairs the prod etcd quorum (and the foundation/share work is integrated).
