# Renderer upstream contract probe (p2-renderer-fleet-upstream-contract, 2027-01-01)

Task: track the upstream renderer contract blocker for the (a) canonical
realization content and (b) equal-cost-multipath (ECMP) member set: either a
producer fixture with failing-before/passing-after evidence once the producer
emits them, or the exact current blocker with the failing probe and observed
output. No renderer may invent network semantics, and no retired trace-chain or
legacy multi-layer spec document is reintroduced.

Applicable FS rows (`~/github/network-codex-agent/GAMP/FS/README.md`):

- FS-161 — renderers consume only the validated canonical realization bundle
  (plus bounded validated platform binding), never raw intent/inventory/CPM.
- FS-168 / FS-169 — renderer consumption and rendered-output coverage: every
  canonical collection required by a target is consumed or explicitly unused;
  every emitted surface derives from canonical fields, no renderer-invented
  policy/route/DNS/NAT/overlay.
- FS-315 — canonical route ownership: one route-selection authority per
  target/family/table/dst/kind/source/priority; duplicate meaning only with
  inspectable provenance; conflicting next-hop sets fail.
- FS-481 / FS-483 — ECMP/liveness are intent-selected optional routing
  behaviors; liveness withdraws only the failed member and its parameters are
  facts. The ECMP member set is the producer's normalized output, not a
  renderer construction.
- FS-982 — host profile stays minimal; bundle production lives behind the
  producer boundary (`library/10-vms/nixos-shell-vm/renderer-pipeline-producer.nix`).

## State of upstream (producer) — fields ARE published

Current producer pins (flake.lock): network-control-plane-model
`bb076194c035e6cd38ed2e64b658851308873d46`, network-realization-model
`78cfcb1361d01a436361e240e4c58e850405d2b7`, network-realization-schema
`91d62a2b10c6603a3b7a19402f806f98bcbf9bc4`.

A real bundle built through
`network-labs/tests/lib/model-fixture.sh::build_example_bundle` from
`network-labs/examples/dual-wan` (no ECMP/liveness behavior) carries the full
canonical content:

```
$ jq -c '.canonical | map_values(if type=="array" then length elif type=="object" then (keys|length) else . end)' bundle.json
{"canonicalFirewallRules":7,"canonicalForwarding":1,"canonicalInterfaces":24,"canonicalOverlays":2,"canonicalPolicyRules":514,"canonicalRoutes":327,"canonicalRuntimeTargets":1,"canonicalSites":3}
$ jq -c '[.canonical.canonicalRoutes[] | select(.facts.multipath != null)] | length' bundle.json
8
```

With `equal-cost-multipath` + `liveness` behaviors declared on the two access
nodes (same fixture shape `network-renderer-nixos/tests/test_ecmp_bfd_contract.sh`
builds), the compiled bundle's `canonical.canonicalRoutes` carries the member
set as normalized producer output (`facts.multipath.authority`,
`facts.liveness.required`, `gateway`, `tableId`, `dst`, `interface`):

```
$ jq -c '[.canonical.canonicalRoutes[] | select(.facts.liveness != null or .facts.multipath != null) | {target,dst,gateway,tableId,liveness:.facts.liveness,multipath:.facts.multipath}] | .[0:4]' bundle.json
[{"target":"esp0xdeadbeef-site-a-s-router-policy","dst":"0.0.0.0/0","gateway":"10.10.0.13","tableId":1005,"liveness":null,"multipath":{"authority":"s-router-access-adm-default"}},
 {"target":"esp0xdeadbeef-site-a-s-router-policy","dst":"0.0.0.0/0","gateway":"10.10.0.15","tableId":1005,"liveness":null,"multipath":{"authority":"s-router-access-adm-default"}},
 {"target":"esp0xdeadbeef-site-a-s-router-policy","dst":"0.0.0.0/0","gateway":"10.10.0.17","tableId":1006,"liveness":null,"multipath":{"authority":"s-router-access-mgmt-default"}},
 {"target":"esp0xdeadbeef-site-a-s-router-policy","dst":"0.0.0.0/0","gateway":"10.10.0.19","tableId":1006,"liveness":null,"multipath":{"authority":"s-router-access-mgmt-default"}}]
```

The realization layer projects all eight schema-listed collections unchanged
(`validateRendererInput(...).structuralView.model.canonicalRoutes` length 327,
`canonical` keys = the full closed set), and the NixOS renderer consumes them:
with `lib.renderer.canonical.hostConfiguration` on this bundle the upstream
selector's FRR config emits the ECMP defaults and BFD-gated static routes
(`ip route 0.0.0.0/0 10.10.0.4 table 1001 bfd` … `10.10.0.6 table 1006 bfd`)
and the policy container emits one ECMP default per carrier table
(`table 1005` gateways .13/.15, `table 1006` gateways .17/.19).

## The blocker — the Containerlab/Linux renderer still gates multipath off

`network-renderer-containerlab-linux-backend` is a NixOS-lab-equivalence peer
renderer (FS-150, FS-168, FS-169, FS-770). Its static-route path hard-codes
the multipath authority gate to `False`:

`clabgen/s88/CM/linux_routes.py`:

```
def _has_explicit_multipath_authority(groups, dst) -> bool:
    """...
    Currently no multipath authority mechanism exists; this is a
    construction stub that returns False until the upstream contract
    is implemented.
    """
    return False
```

The gate is called from `_append_route_groups` only for routes that reached
`_render_default_routes` (i.e. main-table default routes, `policyOnly != True`).
The ECMP member set the producer publishes lives in `canonicalRoutes` rows
with `facts.multipath.authority` (and `policyOnly: true` for the policy-derived
defaults); the clab solver projection
(`clabgen/cpm_solver.py::control_plane_model_to_solver_json` via
`clabgen/cpm_runtime.py`) does carry those rows on the interface's `routes`
(`multipath: {authority: "adm-default"}`, `liveness: {required: true}`,
`policyOnly: true`, `tableId`), but `_render_default_routes` skips every
`policyOnly: true` row and `_render_static_routes` only emits p2p next-hops
without tables, so on the real ECMP bundle the static-route renderer emits
**no** ECMP default and instead silently drops the conflicting next hops:

```
$ python3 - <<'PY'
import json, sys
sys.path.insert(0,'.')
from clabgen.cpm_solver import control_plane_model_to_solver_json
from clabgen.canonical_bundle import control_plane_envelope
from clabgen.s88.CM.linux_routes import _render_default_routes, _render_static_routes
b = json.load(open('bundle.json'))            # dual-wan + equal-cost-multipath + liveness
sj = control_plane_model_to_solver_json(control_plane_envelope(b))
n = sj['enterprise']['esp0xdeadbeef']['site']['site-a']['nodes']['s-router-upstream-selector']
eth_map = {k: 'eth%d' % i for i, k in enumerate(sorted(n['interfaces']))}
print('default cmds:', _render_default_routes(n, eth_map))
print('static tables:', sorted({c.split('table ')[1].split()[0] for c in _render_static_routes(n, eth_map) if 'table ' in c}))
PY
default cmds: []
static tables: []
```

The policy-routing path (`clabgen/s88/CM/linux_policy_routes.py::render`) does
emit `nexthop via … nexthop via …` defaults per policy table on the same bundle,
but the static/main-table path the ECMP contract is asserted on
(`network-renderer-nixos/tests/test_ecmp_bfd_contract.sh`:
`policyFrrOwnsEcmp`, `selectorBfdStaticRoutes`, `selectorNetworkdDoesNotOwnEcmp`)
never calls the stub gate: the ECMP rows are `policyOnly: true` and carry a
`tableId`, `_render_default_routes` skips them, and `_has_explicit_multipath_authority`
returns `False` for any group that does reach `_append_route_groups`. The
member set is present in the solver node's interface routes; the clab static
route path just does not map it.

## Second, independent clab blocker (canonical content)

The exactly-same ECMP bundle also fails the clab generator end to end on the
canonical forwarding content the producer does publish:

```
$ nix run --extra-experimental-features 'nix-command flakes' --no-write-lock-file \
    "path:$PWD#generate-clab-config" -- bundle.json fabric.yml bridges.nix
...
File ".../clabgen/s88/EM/interface_names.py", line 8, in require_runtime_name
    raise ValueError(f"{context} is missing explicit interface name")
ValueError: forwardingIntent.rules.toInterface is missing explicit interface name
```

The `network-labs/examples/dual-wan` base bundle (no behaviors) renders
successfully through the same generator; the ECMP variant fails because the
canonical runtime target's `forwardingIntent.rules` for the selector/core rows
carries `toInterface: null` while `require_runtime_name` demands an explicit
name. That is a clab-side consumption gap on canonical forwarding content, not
a missing producer field (FS-168/FS-169) — the member set and the forwarding
rules are both in the validated bundle.

## Conclusion

The upstream producer already publishes both contracts (canonical realization
collections and the ECMP member set in `canonicalRoutes` facts); the NixOS
renderer consumes them. The renderer that does not yet consume them is
`network-renderer-containerlab-linux-backend` (its multipath authority gate is
a stub that returns `False`, and its solver projection drops the canonical
`facts`/route-table rows). Per the FS ownership rule the fix belongs in that
renderer layer (not here, and not by inventing ECMP semantics in the nixos
host profile). Until that peer renderer maps the published member set, this
task stays queued as the recorded upstream blocker.

Real targeted NixOS eval run against the affected host while probing:
`nix eval .#nixosConfigurations.s-router-neon-new.config.containers` (all 16
containers evaluate; `upstream-selector` FRR config is emitted, sysctls
`net.ipv4.fib_multipath_hash_policy`, `net.ipv4.fib_multipath_use_neigh`,
`net.ipv6.fib_multipath_hash_policy` are set). No `nixos-rebuild` was run.
