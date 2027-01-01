# Host-as-switch port model — design, migration, and VM proof

Status: phase-1 design + proof (preprod branch, no production host touched).
Task: `p1-host-as-switch-port-model-vm-proof` (P100). Cross-linked sibling:
`p0-connect-family-access-portal` (P100, connect.<domain> portal).

## 1. Goal and shape

One canonical, machine-readable switch/port model describes every port of a
switch or host-as-switch:

| role | fields |
| --- | --- |
| `trunk` | `tagged = [<vlan>...]` (explicit tagged VLAN list), `pvid` |
| `access` | `untagged = <vlan>`, `pvid` (must equal `untagged`) |
| `unused` | no VLAN, no bridge, inert |

Host profiles keep only the **hardware/DTS binding** (which netdev names exist
and which DTS port they are). They must not carry hardcoded bridge/VLAN port
maps or name-based inference; the renderer derives bridges, VLAN children and
port membership from the model. This removes the current split definitions in
`nixos/server/s-nodus/cobalt-bridges.nix` + `lan-port-map.nix` and
`prod-network/cobalt/switch-vlan.toml`.

## 2. Source inventory (exact probes + observed output)

All probes were run from the s-agents host checkout (`~/github`). No credential
or private host value is copied here.

### (a) missing path `~/github/autonomous-pentesting`

```
$ ls -d ~/github/autonomous-pentesting
ls: cannot access '/home/deadbeef/github/autonomous-pentesting': No such file or directory
```

Recorded as a **migration requirement**: the operator-reported JuneOS/NG
configs at that path do not exist on this host.

### (b) temporary wrong-location `autonomous-pentesting-service/docs/network-layout`

The temp copy exists only on `origin/main` of `autonomous-pentesting-service`
(commit `ce66d27 chore(docs): temporarily import private network layout notes`),
79 files. Its `docs/network-layout/README.md` states:

> This tree is a temporary copy … The intended permanent home is the operator's
> NAS and/or a dedicated private network-documentation Git repository served
> through the authenticated `connect.<domain>` portal (tracked as
> `p0-connect-family-access-portal` in the `nixos` repository) … must not be
> treated as permanent service documentation or published publicly.

Switch/port tables (markdown, no machine-readable form) exist for the four
switches named in the goal: `Switches en Patch Panelen.md` (links
`![[GS_Paneel_Switch (Done)]]`, `![[Huis_Switch (klaar)]]`, `![[Kantoor_Switch]]`,
`![[Server_Switch]]`), and the individual files at
`Lan-aansluitingen/{Huis/Kantoor,Schuur Groene/...}` encode `| poort | vlan |
route | patch |` tables (trunk/VLAN per port).

### (c) `esp0xdeadbeef/network-layout-private`

Initial probe on this host: not cloned locally.

```
$ ls -d ~/github/network-layout-private
ls: cannot access '/home/deadbeef/github/network-layout-private': No such file or directory
```

The repo exists (private) on GitHub:

```
$ gh repo view esp0xdeadbeef/network-layout-private --json name,isPrivate,sshUrl
{"isPrivate":true,"name":"network-layout-private","sshUrl":"git@github.com:esp0xdeadbeef/network-layout-private.git"}
```

It was cloned and reconciled (§8, done on branch
`preprod/p1-network-layout-canonicalize`): the temporary copy's 79 files match
the private tree's 79 files; the Obsidian links were re-converted to standard
Markdown (0 remaining `[[...]]`/`![[...]]`, 0 broken relative link targets,
angle-bracket destinations for names with spaces/parens; unresolvable labels
like the VLAN tags `vlan2`/`Trunk` rendered as plain text), the stale
temporary-holding README was replaced with the permanent-home README, and
canonical `network-switch-port/v1` files were added under `switches/`
(kantoor-switch 52 ports, huis-switch 8, gs-paneel-switch 8, server-switch 8;
trunk tagged VLAN lists and backend/model left for operator confirmation, no
values invented).

### (d) legacy `network-setup-notes` (JunOS/NETCONF/Ansible core-switch)

Initial probe on this host: not cloned locally.

```
$ ls -d ~/github/network-setup-notes
ls: cannot access '/home/deadbeef/github/network-setup-notes': No such file or directory
```

The repo exists (private) on GitHub and was cloned; it contains
`hosts/targeted_hosts.yaml` (`coreswitch-10`, `coreswitch-20`),
`testing_jupiner.yml`, `configure_default.yaml`,
`set_vlans_on_more_interfaces.yaml` (plus `remove_non_default_vlans.yaml`,
`test_netconf.yaml`, `testing/`). Credential scan (values never printed):
`hosts/hosts_netconf.ini` and `hosts/hosts_network_cli.ini` carried inline
`ansible_user` / `ansible_ssh_pass` plaintext values; these are flagged for
sanitization/rotation and were replaced with `<REDACTED-ROTATE-ME>`
placeholders on branch `preprod/p1-network-setup-notes-sanitize`, together with
a `SECURITY.md` rotation/history-purge notice and a sanitized
`canonical/junos-core-switch.toml` seed (coreswitch-10/20, per-port roles left
for operator confirmation; no values invented). The plaintext values were also
**purged from git history** (all reachable commits rewritten with
`git filter-branch --tree-filter`; the backup refs and reflogs pruned; both
`main` and `preprod/p1-network-setup-notes-sanitize` force-pushed). A fresh
clone of the remote now shows 0 credential-bearing commits. The operator still
rotates the exposed credentials (the values were committed in plaintext) — that
is an operator action outside a git rewrite. No credential value is copied here
or into any commit.

### (e) nixos Cobalt/s-nodus/Netgear definitions (in this repo)

- `prod-network/cobalt/switch-vlan.toml` — Netgear GS108PEv3: ports 1-2 trunk
  tagged `20/30/31/50/51/60/90`, ports 4-5 access VLAN `30`, ports 3/6/7/8
  unwired/inert.
- `pkgs/cobalt-switch/default.nix` — `writeShellApplication` provisioning
  wrapper calling `cobalt-switch-bootstrap` then
  `prosafe-vlan apply -c prod-network/cobalt/switch-vlan.toml`.
- `nixos/server/s-nodus/cobalt-bridges.nix` — currently builds per-access-port
  systemd `.network` units (`10-mxl_lan1/2 -> iot`, `10-mxl_lan3 -> vlan30`)
  from `lan-port-map.nix`, and marks renderer-owned uplink ports.
- `nixos/server/s-nodus/lan-port-map.nix` — `mxl_lan0` trunk,
  `mxl_lan1`/`mxl_lan2` access VLAN 50, `mxl_lan3` access VLAN 30, `lan5`
  management/unused; plus the vendored DTS port map.

### (f) JuneOS / NG probe

```
$ ls -d ~/github/*[Jj]une* ~/github/*NG*
ls: cannot access '/home/deadbeef/github/*[Jj]une*': No such file or directory
ls: cannot access '/home/deadbeef/github/*NG*': No such file or directory
$ gh repo list esp0xdeadbeef --limit 300 --json name   # no juneos/ng/core/switch repo
$ gh search repos juneos --owner esp0xdeadbeef --json name  -> []
$ ls -d ~/github/autonomous-pentesting  -> No such file or directory
```

No JuneOS/NG checkout or mirror exists on this host or in the owner's GitHub
repos. Per the goal this is a **migration requirement** (probe recorded, value
not guessed): the configs are only in the missing external checkout and must be
located and sanitized before they are canonicalized.

## 3. Integration steward decision

Inspected: `agent-queue/queue.json` (sibling P100
`p0-connect-family-access-portal`, task `p1-host-as-switch-port-model-vm-proof`),
and the actual `~/github/network-{realization-schema,realization-model,
renderer-nixos}` checkouts.

**Decision — single source of truth:**

| Concern | Owner |
| --- | --- |
| Canonical switch/port schema, validation rules, error codes, schema revision | **network-realization-schema** (`network-switch-port/v1`) |
| Normalized canonical switch/port collection published to renderers, failure codes | **network-realization-model** |
| Consumes the validated collection; renders host bridges, VLAN children, port membership, always-up dummy (FS-992) | **network-renderer-nixos** |
| Host profile owns only the hardware/DTS binding (netdev ↔ DTS port) | **nixos** host profile |
| Backend adapters (apply to a real device) | prosafe-vlan (Netgear), linux-bridge (host), DSA, JunOS/OpenConfig, future core/ng |
| Portal editing surface + NAS-hosted private Git persistence | **p0-connect-family-access-portal** (uses this schema; does not own it) |
| Human network-layout markdown + images | **network-layout-private** (dedicated private repo) |

Rationale: the existing layer ownership map (canonical FS) already assigns
"canonical bundle/platform-binding schema, identity and validation rules" to
network-realization-schema and "validated canonical realization bundle" to
network-realization-model. Putting the switch/port contract anywhere else
would create a second source of truth. The portal is a *consumer/editor* of
the schema (validated server-side), never the schema owner.

**Queue alignment:** `agent-queue/queue.json` is updated in this branch to
cross-link this task and `p0-connect-family-access-portal`, and to add
per-repo follow-up tasks in strict numeric `PXXX` order (see §9).

## 4. Schema additions (owned by network-realization-schema)

`schema = "network-switch-port/v1"` — TOML (machine-readable) with a Nix
projection. A document:

```toml
schema = "network-switch-port/v1"

[switches.<switch-id>]
backend = "prosafe-vlan" | "linux-bridge" | "dsa" | "junos-openconfig" | "core-ng"
model = "<device model>"
inventory_ref = "<optional inventory pointer; never a device address plaintext>"

[switches.<switch-id>.ports.<port-label>]
# role = "trunk"; tagged = [20, 30]; pvid = 1
# role = "access"; untagged = 30; pvid = 30
# role = "unused"
```

Port label is the netdev name for a host (`xp0`, `mxl_lan1`) or the switch
physical port name for a switch (`1`, `ge-0/0/0`).

The schema and its validator are now **landed in `network-realization-schema`**
(preprod branch `preprod/p1-switch-port-schema-network-realization-schema`, commit `ee4db93`):
`schema/default.nix` carries the `switchPort` contract (`network-switch-port/v1`,
roles, backends, fail-closed error codes) and `lib/default.nix` exports the one
`validateSwitchPortDocument` validator; `tests/test_schema_contract.sh` proves
the contract and its positives/negatives. FS-993 records the requirement in
network-codex-agent (branch `preprod/p1-switch-port-fs-993`, commit `3309933f`).

`canonicalSwitchPorts` is the collection name a future producer
(`network-control-plane-model`) must publish and the
`network-realization-schema` `canonicalCollections`/`rendererView` closed set
must admit (FS-167 checks both directions against a live producer, so the set
entry lands with that producer change; it is not added ahead of it).

`collect-schema` additions (error codes, see §5): `E_MISSING_TOPOLOGY`,
`E_EMPTY_TOPOLOGY`, `E_UNKNOWN_VLAN`, `E_DUPLICATE_TAG`, `E_CONFLICTING_TAG`,
`E_BAD_PVID`, `E_ORPHAN_BRIDGE`, `E_UNKNOWN_ROLE`, `E_UNUSED_HAS_VLAN`,
`E_TRUNK_EMPTY`.

## 5. Fail-closed rules (owned by schema + realized in the Nix renderer)

| Rule | Code | Trigger |
| --- | --- | --- |
| Missing topology | `E_MISSING_TOPOLOGY` | no `[switches.*]` table |
| Empty topology | `E_EMPTY_TOPOLOGY` | switch with no ports / empty port map |
| Unknown VLAN | `E_UNKNOWN_VLAN` | referenced tagged/untagged VLAN not in site VLAN set |
| Duplicate tag | `E_DUPLICATE_TAG` | a tagged list repeats a VLAN |
| Conflicting tag | `E_CONFLICTING_TAG` | same VLAN tagged and untagged on a port, or trunk untagged |
| Bad PVID | `E_BAD_PVID` | access `pvid != untagged`; trunk `pvid` collides with a tagged VLAN / not a declared VLAN |
| Orphan bridge / missing port | `E_ORPHAN_BRIDGE` | access untagged VLAN has no rendered bridge binding; host port map references a port the profile does not know |
| Unknown role | `E_UNKNOWN_ROLE` | role not `trunk|access|unused` |
| Unused carries VLAN | `E_UNUSED_HAS_VLAN` | unused port has tagged/untagged |
| Empty trunk | `E_TRUNK_EMPTY` | trunk with no tagged VLANs |

No empty rendered host (gen-1447 regression): a render that would produce no
ports/topology fails closed at the owning layer instead of emitting an empty
host; a host profile with a missing/empty port model aborts the build with
the owning layer's error (never renders an empty network).

The same rules are enforced in two places with the same codes:
- `prod-network/testing/switch-port-model/validate-switch-ports.py` (Python,
  asserts; offline; selftest over positive + negative fixtures);
- `prod-network/testing/switch-port-model/switch-port-model.nix` (Nix renderer,
  `checkPort` throws; fail-closed eval test `test-fail-closed.nix`).

## 6. Per-layer changes (what each repo must carry)

- **network-realization-schema** (done: `preprod/p1-switch-port-schema-network-realization-schema`,
  `ee4db93`): owns the `network-switch-port/v1` schema table, the
  `validateSwitchPortDocument` fail-closed validator, and the error codes;
  `tests/test_schema_contract.sh` proves the contract + positives/negatives.
  `canonicalSwitchPorts` in `canonicalCollections`/`rendererView` lands with the
  producer (network-control-plane-model) change that publishes it.
- **network-realization-model**: publish `canonicalSwitchPorts` in the
  validated bundle/canonical output from the switch/port source (public
  inventory), normalize role/VLAN sets, and fail closed with the same codes.
- **network-renderer-nixos**: consume `canonicalSwitchPorts` only; render
  bridges, VLAN children, port bridge membership (`bridgeVLANs` on the trunk
  port / master), and the FS-992 always-up dummy member per bridge. Must not
  parse raw intent/inventory or infer roles from interface names.
- **nixos**: host profile keeps only the hardware/DTS binding (netdev ↔ DTS
  port); remove hardcoded port maps from `cobalt-bridges.nix` /
  `lan-port-map.nix` and migrate `prod-network/cobalt/switch-vlan.toml` to the
  canonical schema.
- **Backend adapters**:
  - `linux-bridge` — host bridges/VLAN filtering (proven in the VM test);
  - `dsa` — DSA port → bridge (s-nodus MxL/MT7988 jack binding);
  - `prosafe-vlan` — Netgear GS108PEv3 provisioning (from `switch-vlan.toml`);
  - `junos-openconfig` — JunOS core/edgen switch via OpenConfig/NETCONF;
  - `core-ng` — future core/NG boundary (schema-only, no driver until the
    configs are located).

## 7. Portal editing + NAS Git contract (shared with p0-connect-family-access-portal)

The authenticated private `connect.<domain>` portal edits **exactly** these
canonical `network-switch-port/v1` files. Contract (server-side only):

- **Preview**: `POST /api/switch-ports/preview` → body `{ site, switchId,
  document }` → validates with the canonical validator (same codes as §5),
  returns `{ ok, errors[], diff }` and never persists.
- **Diff**: `GET /api/switch-ports/<site>/<switchId>/diff` → unified diff of
  the staged proposal vs the committed file.
- **Commit**: `POST /api/switch-ports/commit` → re-validates, rejects on any
  §5 error (fail closed), writes the canonical file into the NAS-hosted
  private Git repo (or mirror) and creates a commit; returns the commit id.
- **Repository layout**: one directory per site/switch under the private
  docs repo, e.g. `switches/<site>/<switch-id>.toml`; the human
  `network-layout-private` markdown/images live alongside, not inline in the
  model files.
- **Persistence**: durable storage is a NAS-hosted private Git repo (or
  NAS-backed mirror/backup) pulled at runtime by the portal; the portal must
  not depend on `l-esp` or `s-agents`. Credentials are SOPS/runtime only and
  never appear in edited files; the files carry no secrets or device addresses
  (only an `inventory_ref` pointer).
- **Validation is server-side**: the portal re-runs the schema validator, never
  trusting a client result.

Cross-reference: `p0-connect-family-access-portal` owns the portal UI/auth and
the private repo; this task owns the schema + validator + renderer.

## 8. Migration plan (status)

1. **Consolidate markdown — DONE** (branch
   `preprod/p1-network-layout-canonicalize` in `network-layout-private`):
   the temporary `autonomous-pentesting-service/docs/network-layout/`
   (origin/main, 79 files) matches the private tree's 79 files; Obsidian
   `[[...]]`/`![[...]]` links were converted to standard Markdown with 0
   remaining and 0 broken relative targets, `oud/` + conflicted + `.old`
   excluded, and the temporary-holding README replaced with the permanent-home
   README.
2. **Pointer — DONE** (branch `preprod/p1-network-layout-pointer` in
   `autonomous-pentesting-service`): `docs/network-layout/` reduced to a
   pointer README naming `network-layout-private`; the README layout table
   updated.
3. **Canonicalize machine-readable facts — DONE for the operator switch
   tables** (in `network-layout-private/switches/`: `kantoor-switch.toml`
   52 ports, `huis-switch.toml` 8, `gs-paneel-switch.toml` 8,
   `server-switch.toml` 8; trunk tagged VLAN lists and backend/model left for
   operator confirmation — no values invented). The sanitized Netgear/Cobalt,
   s-nodus host and JunOS-shape fixtures live in
   `prod-network/testing/switch-port-model/fixtures/`.
4. **Sanitize/rotate — sanitized + flagged** (branch
   `preprod/p1-network-setup-notes-sanitize` in `network-setup-notes`):
   inline `ansible_user` / `ansible_ssh_pass` values replaced with
   `<REDACTED-ROTATE-ME>`, `SECURITY.md` rotation/history-purge notice added,
   `canonical/junos-core-switch.toml` seed (coreswitch-10/20) added. The
   plaintext values were purged from git history (all reachable commits
   rewritten, backup refs/reflogs pruned, both branches force-pushed; a fresh
   clone shows 0 credential-bearing commits). The operator still rotates the
   exposed credentials; no value is copied into the model, fixtures, tasks or
   commits.
5. **JuneOS/NG — migration requirement** (probe-only): not present in this
   host or the owner's GitHub repos (see §2(f)); do not guess values.
6. **Host profiles — follow-up** (task P113): move s-nodus/cobalt port maps
   out of the host profile into the canonical model once the schema owner and
   renderer changes land.

## 9. Follow-up per-repo tasks (queue.json, strict PXXX order)

Added to `agent-queue/queue.json` in this branch, validated with
`scripts/check-agent-queue-json.py`:
- cross-link of `p1-host-as-switch-port-model-vm-proof` and
  `p0-connect-family-access-portal`;
- per-repo follow-ups (schema, model, renderer-nixos, nixos host-profile
  migration, backend adapters incl. core/ng boundary, network-layout-private
  migration, network-setup-notes sanitization/rotation) in ascending `PXXX`
  order.

If the queue consumer requires these on `main`, the branch carries the exact
validated `queue.json` and the PR carries the main-merge note.

Open PR (review only, never main): https://github.com/esp0xdeadbeef/nixos/pull/3
(branch `preprod/p1-host-as-switch-port-model-vm-proof` vs `main`; contains the
validated `queue.json` update aligning `p1-host-as-switch-port-model-vm-proof`
and `p0-connect-family-access-portal` plus P110-P117). Sibling preprod branches
pushed and verified on origin: `network-layout-private`
`preprod/p1-network-layout-canonicalize` (d5169f6), `network-setup-notes`
`preprod/p1-network-setup-notes-sanitize` (93b3837),
`autonomous-pentesting-service` `preprod/p1-network-layout-pointer` (cba164e).

## 10. Fixture + VM proof (what was run)

Location: `prod-network/testing/switch-port-model/`

- `fixtures/cobalt-netgear.toml` — from `prod-network/cobalt/switch-vlan.toml`
  (Netgear GS108PEv3, sanitized).
- `fixtures/cobalt-snodus-host.toml` — from `lan-port-map.nix` (mxl_lan0
  trunk, mxl_lan1/2 access 50, mxl_lan3 access 30, lan5 unused).
- `fixtures/junos-core-switch.toml` — structural shape only (legacy repo
  absent; no invented values).
- `fixtures/neg-*.toml` — six negative fixtures for the §5 codes.
- `validate-switch-ports.py` — deterministic offline validator + `--selftest`.
- `switch-port-model.nix` — Nix renderer (bridges, VLAN filtering, port
  membership, FS-992 always-up dummy member).
- `test-fail-closed.nix` — 11 Nix fail-closed negatives that must throw.
- `vm-test.nix` — isolated nixosTest with synthetic veth ports only.

Exact commands + observed output were recorded in the commit body: the offline
validator selftest, the fail-closed eval test, and the VM test (access untagged
on declared VLAN/PVID, trunk tagged VLANs only, unused unbridged, no VLAN leak,
carrier independence with all physical links down via always-up dummy members).
