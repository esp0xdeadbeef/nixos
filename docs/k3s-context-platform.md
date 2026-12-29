# Context-segmented k3s platform

This document describes the portable k3s platform, its workload contexts,
network realization boundary, offline production supply, edge active/passive
switch, and runtime SOPS schemas. It contains no private domains, addresses,
hostnames or secret values.

## Contexts and network realization

- Site models (`prod-network/testing/intent{,-neon,-cobalt}.nix` and matching
  inventories) declare `contextSegmentation` (zones, traffic classes, contexts,
  explicit site relations default-deny) and `contextProfiles` (namespace, VLAN,
  overlay, domain secret key, storage, PSA, encrypted backup, ingress/egress
  namespaces).
- `library/10-vms/nixos-shell-vm/context-realization-producer.nix` validates
  and normalizes those sources into one artifact with
  `schemaRevision = gamp-workload-context-realization/v1`. Overlapping
  prefixes, duplicate namespaces/VLANs, unknown contexts/tenants/overlays,
  missing cross-site/cross-context denials and widening cross-context allows
  fail closed.
- `profiles/nixos/containers/k3s-context-renderer.nix` accepts **only** that
  normalized artifact (raw intent/inventory rejected) and renders per-context
  Namespace, RBAC, ResourceQuota, LimitRange, PSA labels, scoped secret
  references, Ingress placeholder, PVC, encrypted backup policy, Capsule
  Tenant, Kyverno guardrails, Multus NetworkAttachmentDefinition, default-deny
  NetworkPolicy and CiliumNetworkPolicy, plus the egress-proxy/ingress-gateway
  platform namespaces.
- First-class contexts: `private`, `business`, `shared-profiles`, `operator`
  and dynamic client sandboxes (`client-<hex-id>` keyed by project id; flat
  client names are rejected). Private workloads run in-platform in the same
  model. Client contexts map to the autonomous-pentesting-service
  `project_members`/`clients.project_id` model and optional per-client private
  k3s; they are never a shared central namespace.
- `scripts/check-k3s-contexts.sh` runs the eval/hermetic contract and negative
  mutation checks.

## Generic k3s node, join-key fail-closed and fencing

- Node identity comes from the VM-instance/hostname inventory
  (`local.k3s.nodeName`, default `config.networking.hostName`), never from
  SOPS. The same host-independent image shape scales by adding a VM with the
  same join key/overlay/domain SOPS.
- `k3s-secret-preflight` verifies the join token, encryption config, etcd CA/
  cert/key (when external etcd) and runtime CA are readable and non-empty
  before k3s starts; missing material stops the unit.
- `k3s-identity-fence` claims a Kubernetes Lease
  `autopersist-node-fence-<nodeName>` with a persistent per-instance id. A
  second active instance with the same node identity is fenced and stops k3s;
  a stale holder beyond the timeout may be taken over (replacement).
  `profiles/nixos/containers/k3s-fence.py --selftest` proves the lease logic.
- Runtime cluster material paths (SOPS-materialized, fail-closed): token,
  encryption config, CA, overlay CA/cert/key/endpoint, context domains, backup
  policy, egress allowlist and supply contract. `secrets/k3s-cobalt-cluster.yaml`
  is the declared schema for the isolated cobalt-site cluster.

## Offline production supply and explicit egress (URS-83)

- Production k3s hosts (`local.k3sSupply.prodOffline = true`) drop public
  internet egress at the host firewall, allowing only internal/overlay ranges
  and established flows, and require a SOPS decoupled supply contract
  (`mode=decoupled`, no public endpoints, no customer protected state) before
  k3s starts.
- The operator supply layer (`local.k3sSupplyLayer`, `s-sigma`) publishes a
  pinned-artifact manifest over the overlay; it holds no customer protected
  state and never exposes a public endpoint.
- Non-prod/operator egress uses the context egress proxy path with a SOPS
  fail-closed allowlist (`failClosed=true`, `logging=true`); production
  allowlists may contain only internal/overlay/supply targets.

## Edge active/passive switch and SOPS-only SSH target

- `profiles/nixos/network/edge-ingress.nix` is portable and has no k3s
  membership. `s-delta` runs it live; `s-gamma` renders the same role on
  shadow ports (`local.ingress.shadow = true`, 18080/18443/18444) while legacy
  live services keep 80/443. Cutover/rollback is an operator deployment flag
  change, not a k3s rejoin. Letting the edge dial each cluster ingress over
  that cluster's own overlay uses SOPS `context_edge_routes`; cross-overlay
  forwarding is dropped by firewall rules.
- The s-gamma management SSH target is SOPS-only
  (`/run/secrets/s-gamma-edge-ssh-target.json` schema keys: `host`, `user`,
  `port`, `known_hosts`, `key_ref`, where `known_hosts`/`key_ref` reference
  `/run/secrets/` runtime paths). `local.edgeDeployTarget` validates it and
  refuses to act without an operator approval marker (`/persist/edge-deploy/approved`).
  It must never appear in Nix, docs, queue state, logs or tests, and is not
  exposed to context-agent/MCP secrets.

## Backups and storage (URS-84)

- Per-context PVCs use Longhorn; backup policy manifests declare encrypted,
  environment/site-scoped targets, retention and forbid live cross-site CIFS.
  Production etcd/PVC backups are encrypted outside the cluster and restore-
  verified without public internet egress; testing/labs are disposable; preprod
  retention is opt-in and lightweight.

## Queue accelerator and s-agents migration gate

- Context-scoped parallel execution: `agent-queue/context-lanes.py` serializes
  per-context lanes and shared consume/push gates (`--selftest` proves
  same-context serialization, cross-context concurrency, global push
  serialization and bounded scheduler concurrency).
- The operator context renders a ConfigMap+Job (`operator-p000-tests` in
  `ctx-operator`, no hostPath/token mount) running
  `agent-queue/incluster-p000-tests.py`; the deterministic
  in-cluster/operator-context P000-P099 gate runs the
  queue/priority, context-platform, join-key/fencing, cross-context negative
  and SOPS/secret-leak tests (`scripts/check-s-agents-migration-gate.sh`).
  `s-agents` remains active until this gate is green in the operator context;
  cutover, fallback verification and removal of the old VM/router-bot are an
  operator step and never two active queue workers on one queue.
