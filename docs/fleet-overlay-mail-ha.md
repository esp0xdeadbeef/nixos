# Proposal/decision: fleet Nebula overlay + mail HA on s-delta/s-gamma

Status: **proposal / decision record**, written before any implementation. No
cuts are made by this document; implementation follows in separate, reviewable
changes. No protected `prod-network/prod/` or `prod-network/current/` path is
touched, and no secret value appears here.

Related: `docs/prod-mail-website-migration.md` (mail/website cutover into k3s),
`docs/mail-delivery.md` (relay path), `docs/backup.md` (NAS/offsite backup),
`nixos/server/s-gamma/README.md`, `nixos/server/s-delta/README.md`.

## 1. Decision summary

| # | Decision | Value |
|---|---|---|
| D1 | New fleet overlay subnet | `100.69.0.0/24` (fresh; verified free in-tree, see §2) |
| D2 | Overlay tun device | `nebula.fleet` |
| D3 | Overlay CA/cert/SOPS | own CA + host certs, own SOPS document `secrets/nebula-fleet.yaml` |
| D4 | Bootstrap lighthouses/relays | `s-gamma` (`100.69.0.1`) + `s-delta` (`100.69.0.2`), fixed public endpoints |
| D5 | Optional extra lighthouses | `s-sigma` (`100.69.0.3`) + `s-tau` (`100.69.0.4`), when reachable |
| D6 | Relationship to `nebula.mesh` (`100.64.0.0/24`) | kept running unchanged; new overlay runs in parallel (dual membership), old retired only after every device migrated **and** operator approves |
| D7 | Relationship to prod k3s overlay `100.67.0.0/24` | untouched; the fleet overlay is *not* the cluster backbone |
| D8 | Mail HA | two small resource-bounded containers, roam between `s-delta` and `s-gamma` under 1 GiB, single-writer lease/fencing, mutual backup, NAS backup tertiary-only |
| D9 | Mail contracts | TLS/SPKI/DANE TLSA, DKIM, DNS and the k3s mail workload path are preserved verbatim |

## 2. Subnet selection and overlap verification

Assignments today (verified in-tree, globals and `profiles/nixos/network/`):

| overlay | subnet | owner |
|---|---|---|
| `nebula.mesh` | `100.64.0.0/24` | fleet mesh, static lighthouses `100.64.0.1` (`s-nebula`), `100.64.0.2` (`s-nebula-cobalt`) |
| `nebula.preprod` | `100.66.0.0/24` | k3s preprod trust zone |
| `nebula.prod` | `100.67.0.0/24` | k3s prod trust zone (cluster backbone) |
| `nebula.testing` | `100.68.0.0/24` | k3s testing trust zone |

Chosen: **`100.69.0.0/24`**. It is inside the `100.64.0.0/10` CGNAT block, is
not used by any in-tree overlay, and does not collide with the private
`10.42.0.0/16` pod network or RFC1918 underlays. `100.69.*` appears in the
repository only in the task text (`agent-queue/queue.json`), not in any
NixOS/network config. Before implementation the operator re-runs the
overlap probe on the rendered tree:

```sh
rg -n "100\.69\." --glob '!*.lock' --glob '!secrets/**' \
  --glob '!prod-network/prod/**' --glob '!prod-network/current/**'
```

`100.69/16` is reserved for future fleet-overlay expansion; the first
allocation is a `/24`. Any further fleet overlay must come from a different
`/24` and be added to this table first.

## 3. Overlay CA / certificates / SOPS plan

Independent of every existing overlay — a node that has a `nebula.mesh` cert
must not be trusted by the fleet overlay without its own certificate.

- **CA**: a new Nebula CA (`nebula-fleet-ca.crt` + `nebula-fleet-ca.key`),
  generated once by the operator with `nebula-cert ca -name "nebulafleet"`.
  The CA key never enters the repository, never leaves the operator's
  encrypted custody, and is used only to sign host certificates offline.
- **Host certs**: each host gets `nebula-fleet-host.crt` and
  `nebula-fleet-host.key` signed by that CA with its `100.69.0.X/24` address
  and a name matching the hostname.
- **SOPS document**: one file `secrets/nebula-fleet.yaml`, flat at the repo
  root, encrypted under a new `.sops.yaml` rule for the fleet overlay (see
  §3.1), containing for each participant host only the keys it needs:
  `nebula-fleet-ca-crt`, `nebula-fleet-host-crt`, `nebula-fleet-host-key`,
  and for non-lighthouse members the fixed-endpoint map
  `nebula-fleet-lighthouses` (the fixed public endpoints, listed below).
  The secret values are never printed; only key names are inspected.
- **No shared certificate**: unlike `nebula.mesh` (which uses one
  shared `nebula-ca-crt`/`nebula-host-crt`/`nebula-host-key` trio leaked to
  every member), the fleet overlay issues per-host certs. Removing a host
  means revoking/reissuing the CA or expiring its certificate — not rotating
  a credential every member shares.
- **Rotation**: re-sign a host cert with the same CA; only that host's SOPS
  entry and service restart are affected.

### 3.1 `.sops.yaml` recipients

The new rule follows the existing per-host pattern: each participant host's
age recipient gets access to `secrets/nebula-fleet.yaml`, plus the operator
keys (`l-esp-*`, `l-portal-*`) as for every other fleet secret. No host that
is not a fleet-overlay member gets a recipient entry. The rule is added in
the implementation change; this proposal does not edit `.sops.yaml`.

## 4. Lighthouse / relay topology and no-neon/cobalt bootstrap proof

The old overlay has **static** lighthouse entries in
`profiles/nixos/network/nebula-mesh.nix`:

- `100.64.0.1` -> `192.168.3.10:4242` and `nebula-lighthouse-public-ip:4242`
  (the neon-site `s-nebula` host / its VM),
- `100.64.0.2` -> `10.2.20.2:4242` and `nebula-cobalt-lighthouse-public-ip:4242`
  (the cobalt host, which has no fixed public IP — it is a SOPS placeholder
  resolved at runtime).

So a fresh client's first handshake is forced through a lighthouse that may
be unreachable: `s-nebula` depends on the neon site being power-on, and
`cobalt` depends on a DHCP-ish address that changes when it roams. That is the
bootstrap dependency this proposal removes.

### 4.1 Fleet overlay bootstrap

Every fleet-overlay member configures `lighthouse.hosts` and
`static_host_map` with **only fixed public endpoints**:

| lighthouse | overlay IP | underlay endpoint | fixed? |
|---|---|---|---|
| `s-gamma` | `100.69.0.1` | public IPv4 of `s-gamma` + `:4255` (per-host listen port) | yes — TransIP VPS, stable IPv4 |
| `s-delta` | `100.69.0.2` | public IPv4 of `s-delta` + `:4255` | yes — Hetzner cloud VPS, stable IPv4 |
| `s-sigma` (optional) | `100.69.0.3` | public IPv4 of `s-sigma` + `:4255` | yes — rack host |
| `s-tau` (optional) | `100.69.0.4` | public IPv4 of `s-tau` + `:4255` | yes — rack host |

The underlay endpoints are stored as `nebula-fleet-lighthouses` in
`secrets/nebula-fleet.yaml` (public infrastructure addresses, not secret
per-user data; treat as SOPS material like the existing
`nebula-lighthouse-public-ip` keys) and rendered into `static_host_map`.

- Both `s-gamma` and `s-delta` are fixed public IPv4 endpoints; they are
  exactly the two hosts the mail HA pair already runs on, so no new billing.
- `s-sigma` / `s-tau` join as additional lighthouses only if the underlay
  can be reached from outside the rack. If they are, running a redundant
  three/four-node lighthouse set is preferred (any single one can be down
  while the others still answer handshakes). If they are not reachable from
  the public internet, the set is exactly the two VPS lighthouses and the
  design still works with one of the two down (see §4.3).
- `relay.am_relay = true` and `relay.relays` listing all configured
  lighthouses on every non-lighthouse member; every lighthouse is a relay.

### 4.2 Why bootstrap needs no neon site and no cobalt

1. **Static host map has no `s-nebula` entry and no cobalt entry.** The two
   `static_host_map` keys in the fleet config are (`100.69.0.1`,
   `s-gamma-public:4255`) and (`100.69.0.2`, `s-delta-public:4255`). Neither
   is the neon-site `192.168.3.10` / `s-nebula` nor `10.2.20.2` / cobalt.
2. **`lighthouse.hosts` likewise lists only `100.69.0.1` and
   `100.69.0.2`.** It does not list `100.64.0.1` / `100.64.0.2`, so a member
   never asks the old overlay's lighthouses for discovery.
3. **Both bootstrap endpoints are fixed public IPv4s of the two VPS machines
   that do not depend on the neon site or cobalt.** With neon site powered
   off and cobalt off, a member still reaches `s-gamma`/`s-delta` on the
   public internet and completes a handshake — no state, process or DNS
   record on the neon site or cobalt is consulted.
4. **Bootstrap is independent of `nebula.mesh`.** The fleet overlay and its
   service (`nebula-fleet.service`, tunnel `nebula.fleet`) are declared in a
   separate module; no `static_host_map` entry, `after`/`wants` unit edge,
   or route to `100.64.0.0/16` is referenced. A member can be booted with the
   `nebula.mesh` service stopped and still form the fleet overlay.
5. **Hermetic test**: a unit-style check renders the two lighthouse config
   documents and asserts that `static_host_map` and `lighthouse.hosts`
   contain no `100.64.*` address, no `192.168.3.10`, no `10.2.20.2`, and that
   only fixed underlay endpoints appear. The runtime HAT then re-runs the
   reachability matrix with `s-nebula`, `s-nebula-cobalt` and `nebula.mesh`
   stopped.

### 4.3 Failover with one member (or neon/cobalt) absent

- **One of the two lighthouses absent**: a member dials whichever of
  `100.69.0.1` / `100.69.0.2` answers. Lighthouse discovery is a query, not a
  master — the surviving lighthouse answers, and relayed traffic uses the
  surviving relay. The member's config lists both, so this needs no config
  change on the member.
- **Both VPS lighthouses absent**: if `s-sigma`/`s-tau` are reachable from
  outside they are the additional lighthouses; otherwise the set has no
  backup and the overlay is intentionally down (documented, not a regression
  — the old overlay's single `s-nebula` + no-fixed-cobalt is weaker).
- **Neon site or cobalt absent**: no effect on the fleet overlay (it is not
  in its cert chain, static host map or lighthouse list — §4.2).
- **Old overlay stopped or broken**: no effect — the two overlays share no
  CA, no tun device, no service unit and no process. This is the property the
  migration in §5 relies on.

## 5. Migration: dual-overlay, device-by-device, with rollback

The old `nebula.mesh` (`100.64.0.0/24`) is kept **unchanged** for the whole
migration. It is not edited, re-keyed, re-pointed or removed at any step.

### 5.1 Phase 0 — add the new overlay (no device moves)

1. Generate the fleet CA and the two VPS host certs; seal
   `secrets/nebula-fleet.yaml`.
2. Add the module for the fleet overlay (a parameterized profile, same shape
   as `nebula-cluster.nix`, with `nebula.fleet` and its own service);
   `s-gamma` and `s-delta` become members (lighthouses/relays).
3. Deploy to just those two hosts; verify with the hermetic render and that
   both `nebula-mesh` and `nebula-fleet` services are active together
   (dual membership starts here — lighthouses first).
4. **Gate**: `nebula-mesh` stays running and reachable during all of this.

### 5.2 Phase 1 — old-overlay-first reachability and failover tests

Every test below is **initiated from the old overlay** (from a host on
`100.64.0.0/24`), before any device is migrated:

1. **All-device reachability**: from a `100.64.0.x` host, ping/SSH each
   fleet-overlay member on its `100.69.0.x` address and confirm a handshake.
2. **Lighthouse failover, one member absent**: stop `s-gamma` (or block its
   lighthouse port), confirm members still complete handshakes via `s-delta`
   and traffic flows; restore. Repeat with `s-delta` stopped.
3. **Neon/cobalt absent**: with the neon site and `s-nebula-cobalt` stopped,
   confirm a fleet-overlay member still handshakes and reaches `s-gamma` /
   `s-delta`.
4. **Old overlay down**: stop `nebula.mesh` on a canary member and confirm
   the fleet overlay still comes up (proof of independence).
5. Record exact commands and outputs (no secrets) in the implementation
   change and the HAT record.

### 5.3 Phase 2 — device-by-device migration

Order: `s-gamma`, `s-delta` (already done in Phase 0 as lighthouses), then
`s-sigma`, `s-tau`, `s-nodus`, the laptops (`l-esp`, `l-envil`, `l-portal`,
`l-portal-unstable`), then any hosts/x86 guests still on `nebula.mesh`
(`s-agents`, router hosts, etc. — enumerate with the `nebula-mesh` import
grep during implementation).

Per device:

1. Add the fleet-overlay membership while keeping `nebula.mesh` membership
   (both certificates and both services active).
2. Re-run the old-overlay reachability test to the migrated device.
3. Update services that reach the device over the overlay to prefer the
   `100.69.0.x` address **only** after the HAT passes; keep the `100.64.0.x`
   route working as fallback.
4. Mark the device "migrated" in a ledger committed with the change.

### 5.4 Phase 3 — retirement gate

The old overlay is **not** retired until both are true:

1. Every device appears as migrated in the ledger, and the Phase 2
   reachability test passes to all of them from the old overlay.
2. The **operator approves retirement** in writing (a recorded decision, not
   an agent judgment).

Only then: remove the `nebula.mesh` membership, the old SOPS keys and the
`nebula-mesh` profile per device, one at a time, keeping the previous boot
generation for rollback.

### 5.5 Rollback steps

- **Any single device fails on the new overlay**: stop `nebula-fleet.service`
  on that device (the fleet certificate/SOPS entries can stay); the device
  remains fully reachable on `nebula.mesh` — the old overlay was never
  changed, so rollback is a service stop, not a re-key.
- **A lighthouse misbehaves**: demote it by removing its IP from
  `nebula-fleet-lighthouses` (or stop its fleet service); the other
  lighthouse keeps answering. No member config needs to change because both
  lighthouses are already in every member's list.
- **A fleet certificate is compromised**: revoke by reissuing the CA (or
  letting the cert expire) in `secrets/nebula-fleet.yaml`; the old overlay is
  unaffected because the CA is separate.
- **Migration regression discovered mid-way**: the migrated devices simply
  keep using their `100.64.0.x` addresses (still present); nothing to undo on
  the old overlay. Re-run Phase 2 for the affected device before touching the
  next.

## 6. Mail HA: two resource-bounded roaming containers

### 6.1 Current state (baseline)

- `s-gamma` runs the live mail stack (`postfix`, `dovecot`, `rspamd`, `knot`,
  `nginx`) from `nixos/server/s-gamma/mail.nix` and
  `profiles/nixos/mail/server`; mail state is `/var/vmail`, `/var/dkim`,
  `/var/lib/postfix`, `/var/lib/dovecot`, `/var/lib/rspamd` on `/persist`.
- `s-delta` is an ingress-only VPS with the same directory layout but
  `mail.nix`/`dns.nix`/`web.nix` deliberately **not** imported: two live
  copies of `/var/vmail` are how mail gets corrupted (its README and
  `docs/backup.md` both say so).
- A production k3s mail Deployment on the `mail-data` Longhorn PVC is the
  target of `docs/prod-mail-website-migration.md`; the relay path is
  `s-gamma` port `2525` only.
- Both `s-gamma` and `s-delta` are **1 GBP VPSes**: 1 vCPU, ~845 MiB usable
  RAM, 2 GiB root tmpfs + 96 GiB `/persist`, 4 GiB swap.

### 6.2 Target shape

Replace the monolithic host mail stack with **two identical small
containers** (e.g. `systemd-nspawn` units on the two hosts, one per host),
each bounded:

- **Resource bounds**: `MemoryMax=512M` (or 700M — size against the 845 MiB
  usable figure), `CPUQuota=100%`, `TasksMax` and disk quota for the state
  volume, `IO` bounded. A container must fit the 1 GiB envelope with room
  for SSH and the base system; the implementation change records the measured
  `ps`/cgroup figures.
- **One writer, no dual writer**: a **lease/fencing** token decides which
  container is the active writer. Only the lease holder starts
  `postfix`/`dovecot`/`rspamd` and listens on the mail ports; the other
  container is a warm standby (state synced, services stopped). The lease is
  short-TTL and renewed; on expiry the standby fences the old writer (e.g.
  a fencing epoch included in the lease, checked before any state write) and
  takes over. No two writers ever touch `/var/vmail` at once — the same
  invariant the migration script already enforces with `final-sync`
  refusing while the source is active.
- **Mutual backup**: `s-delta` and `s-gamma` each keep an encrypted copy of
  the mail state of the other (rsync over the fleet overlay or SSH, transport
  TLS-encrypted; nothing printed). Losing either VPS leaves the other holding
  a full copy, and the lease holder is the only writer.
- **NAS backup is tertiary, not an HA dependency**: the real NAS backup
  resumes when the neon site/NAS is online again. No HA decision (lease
  acquisition, failover, state sync) waits on the NAS; `nas-mirror` is a
  best-effort daily copy, and its failure is a status-report item, not a
  failover trigger. `docs/backup.md` already marks mail as having only the
  single NAS copy; this design adds the two-host mutual copy, keeping the
  NAS as the third, off-site copy once it is reachable.

### 6.3 Failover flow

1. Active container on `s-gamma` crashes/stops or the whole VPS is lost.
2. Lease expires on the standby (`s-delta`).
3. Standby fences the old writer (epoch check), promotes itself, starts
   postfix/dovecot/rspamd on the same listener ports.
4. Mail ports are reachable because both `s-gamma` and `s-delta` are public
   edges with the same DNS names (the same edge-swap property
   `docs/prod-mail-website-migration.md` relies on for website failover).
5. When `s-gamma` returns it is a standby, not a second writer — the lease
   epoch prevents it from writing until it re-acquires.

### 6.4 1 GB fit

- On each VPS the container is bounded to a fraction of the 845 MiB usable
  RAM; the base system (SSH, nebula, base units) keeps the rest.
- The state volume lives on `/persist` (96 GiB), not the 2 GiB root tmpfs, so
  maildirs do not compete with the OS tmpfs.
- The implementation change must measure actual RSS with the mail state
  loaded and shrink/expand `MemoryMax` accordingly; if two bounded containers
  plus system do not fit the 1 GiB envelope, the fallback is a single active
  container plus standby on the other host (never both active).

## 7. Preserved contracts

- **TLS / SPKI**: the mail leaf certificate and its SPKI are unchanged; a
  container taking over serves the same certificate/key material from the
  synced state, so the SPKI stays identical.
- **DANE TLSA**: the `_25._tcp.<mx>` `3 1 1` TLSA record pins the mail leaf
  SPKI. No record is modified by this design; `scripts/check-dns-records.sh`
  and `scripts/dns-delta-plan.py` remain the gate before any roll-out.
- **DKIM**: `/var/dkim` (the `mail.key` selector) is part of the synced state
  and is mounted into the writer so the published DKIM TXT continues to
  verify; no re-keying.
- **DNS**: MX, A/AAAA, SPF, DMARC, TLSA, DKIM, NS/SOA/DS/DNSSEC records are
  not changed by this design. A failover relies on the existing A/AAAA/MX
  target being a name that can point at either edge (the same mechanism the
  prod mail/website migration uses), not on a new record.
- **k3s relay path**: the cluster sends outbound mail to `s-gamma:2525` over
  the cluster's own Nebula overlay; the fleet overlay does not change that,
  and the relay is not duplicated on `s-delta`.
- **No dual writer**: the lease/fencing gate is the same invariant the
  migration tooling already enforces (`final-sync` refuses while the source
  is active); it is preserved, not relaxed.

## 8. Coordination with p0-prod-mail-website-migration

- This design does **not** change the migration tooling or its cutover
  sequence (`scripts/mail-state-migration.py`, `scripts/dns-delta-plan.py`,
  `scripts/prod-mail-website-monitor.py`), nor the relay rule
  (`s-gamma` only, fail closed).
- The production k3s mail Deployment on the `mail-data` Longhorn PVC is the
  destination of that migration. This proposal's two-container HA design is
  the **edge/VPS mail layer** (the legacy `s-gamma` role): it provides a
  live standby while the k3s migration is in flight, and afterwards it is the
  runner-up path if the k3s mail workload is unavailable. The two must not
  both be the writer for the same mailbox set at the same time — the lease/
  fencing gate (§6.2) and the migration's `final-sync` refusal are the two
  halves of that rule.
- Before the k3s cutover, compare the containers' state against the k3s
  `mail-data` PVC exactly as `docs/prod-mail-website-migration.md` already
  requires; run `scripts/check-k3s-clusters.sh` and the DNS checks unchanged.
- If the two designs disagree on ownership at any point, the k3s migration
  wins for production mail and the container stays standby until the
  operator decides.

## 9. Phased rollout and rollback summary

| phase | change | gate | rollback |
|---|---|---|---|
| A | fleet overlay certs + SOPS + module, `s-gamma`/`s-delta` only | hermetic render; both old+new services active | stop fleet service |
| B | old-overlay-first reachability + failover + neon/cobalt-absent tests | all pass, recorded | none needed (no device moved) |
| C | device-by-device dual membership | per-device reachability passes | stop fleet service on device; old overlay untouched |
| D | services prefer `100.69.0.x` | HAT per device | keep `100.64.0.x` route |
| E (operator) | retire `nebula.mesh` | every device migrated + operator approval | previous boot generation |
| M1 | mail container pair on `s-delta`/`s-gamma`, lease/fencing | hermetic under 1 GiB, single-writer proof | stop one container, old units still there |
| M2 | mutual backup + failover HAT | failover/restore test, no dual writer | disable standby sync, keep active writer |
| M3 (deferred) | NAS backup resumes when NAS online | NAS reachable again; tertiary only | no failover dependency |

No phase touches `prod-network/prod/` or `prod-network/current/`; no secret
value is read into logs or the document.

## 10. Implementation plan (changes that follow this proposal)

Each item is a separate change with its own hermetic check; this proposal does
not implement any of them.

1. **`profiles/nixos/network/nebula-fleet.nix`** — a parameterized fleet
   overlay profile (same shape as `nebula-cluster.nix`): `nebula.fleet` tun,
   `nebula-fleet.json` rendered config, `nebula-fleet.service`,
   `lighthouse.hosts` + `static_host_map` from `nebula-fleet-lighthouses`,
   `relay.am_relay`/`relays`, and the same `local_allow_list`/
   `remote_allow_list` exclusions `nebula-mesh.nix` already uses so container
   interfaces are never advertised as underlay endpoints.
2. **`secrets/nebula-fleet.yaml`** — per-host `nebula-fleet-ca-crt`,
   `nebula-fleet-host-crt`, `nebula-fleet-host-key` and
   `nebula-fleet-lighthouses`; added to `.sops.yaml` for the participants
   only. CA key custody stays with the operator.
3. **`s-gamma` / `s-delta` imports** — enable the fleet profile on both as
   lighthouses/relays (`isLighthouse = true`, listen port `4255`). Host
   files list the new `sops.secrets` entries; no `nebula-mesh` line changes.
4. **`s-sigma` / `s-tau`** — add on top of (3) only if their underlay is
   reachable from the public internet; the render/failover tests in §5.2
   decide that before their membership is enabled.
5. **Hermetic check** — a small script under `scripts/` that builds the
   rendered fleet config for a lighthouse and a member and asserts:
   `static_host_map`/`lighthouse.hosts` contain only the fixed endpoints
   (`s-gamma`, `s-delta`, optional `s-sigma`/`s-tau`), never `100.64.*`,
   `192.168.3.10` or `10.2.20.2`; tun is `nebula.fleet`; the old
   `nebula-mesh.json` is unchanged. This is the no-neon/cobalt proof in
   CI, repeated live in the HAT.
6. **Mail containers** — a new profile (e.g.
   `profiles/nixos/mail/roaming.nix`) declaring the two bounded container
   units, the lease/fencing unit and the mutual-backup timer, plus a
   hermetic self-test that proves the standby never starts a writer while the
   lease is held. Existing `nixos/server/s-gamma/mail.nix` units are added
   to the migration ledger and only stopped after the container failover
   HAT passes; `docs/prod-mail-website-migration.md` remains the authority
   for the k3s cutover.
