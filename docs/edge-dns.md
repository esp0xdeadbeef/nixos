# Per-overlay edge DNS on s-delta

This is the design and audit record for `p0-edge-unbound-per-overlay-dns`
(`s-delta` public edge). No real domains, public addresses, secret values or
private URLs are recorded here; only private overlay ranges are named.

## Design summary

- **One dedicated Unbound instance per context overlay**:
  `edge-dns-unbound-prod.service`, `edge-dns-unbound-preprod.service` and
  `edge-dns-unbound-testing.service` (separate units, not views in one
  Unbound). Each has its own config, cache/working directory, state directory,
  runtime directory and service user. Unbound's reply/record caches are
  process-local in memory, so separate processes cannot share cache entries;
  the per-overlay cache directory is Unbound's `directory` working directory
  and `StateDirectory=edge-dns/<overlay>` owns the state directory.
- **Mesh is excluded**: `nebula.mesh` (`100.64.0.0/24`) is fleet management, not
  a context DNS overlay. No Unbound listener exists for mesh, and the mesh
  lighthouses (`100.64.0.1`-`.4`), peers/certs, static maps and 4242/4255
  old-client ports are unchanged.
- **No single-instance views and no plain nft DNS redirects**: no `view:` /
  per-view forward-zone in Unbound; no `REDIRECT`/`DNAT` rule sends port 53 to
  another resolver. Each process binds only its overlay edge address.

## Listeners and isolation

| Overlay | Listener | Access-control | Config / cache / state |
| --- | --- | --- | --- |
| `prod` | `100.67.0.20@53` | `100.67.0.0/24` | `/run/edge-dns/prod/unbound.conf`, `/var/cache/edge-dns/prod`, `/var/lib/edge-dns/prod` |
| `preprod` | `100.66.0.20@53` | `100.66.0.0/24` | `/run/edge-dns/preprod/unbound.conf`, `/var/cache/edge-dns/preprod`, `/var/lib/edge-dns/preprod` |
| `testing` | `100.68.0.20@53` | `100.68.0.0/24` | `/run/edge-dns/testing/unbound.conf`, `/var/cache/edge-dns/testing`, `/var/lib/edge-dns/testing` |

Each instance also has dedicated `/run/edge-dns/<overlay>` (config directory
holding `unbound.conf` and the manifest), `/run/edge-dns/<overlay>/run` (pid
runtime directory), a dedicated `edge-dns-<overlay>` system user, and
`CacheDirectory`/`StateDirectory=edge-dns/<overlay>`. The rendered config sets
`directory: "/var/cache/edge-dns/<overlay>"` and
`pidfile: "/run/edge-dns/<overlay>/run/unbound.pid"`. Access-control allows
exactly that overlay CIDR and refuses every other source (including other
overlays and loopback except where a shadow-hermetic render explicitly uses a
loopback scope).

The renderer (`profiles/nixos/network/edge_routes.py` +
`render-edge-dns.py`) validates the spec and routes fail-closed before writing
a config:

- listener must not be a wildcard bind and (live mode) must be on its own
  overlay with access-control equal to that overlay CIDR; shadow mode requires
  a loopback listener/access-control, distinct per overlay (the Nix module uses
  `127.0.70.10`/`127.0.70.0/24`, `127.0.71.10`/`127.0.71.0/24`,
  `127.0.72.10`/`127.0.72.0/24` for preprod/prod/testing and ignores any live
  etcd addresses while `shadow = true`);
- overlays must be exactly the configured context overlays (no `mesh`);
- config/cache/state/runtime directories and service users must be distinct;
- every route domain must have a valid environment/overlay/context and host on
  that overlay;
- config/cache/state markers are self-checked in the rendered output, including
  `directory:` matching the cache-dir marker and `pidfile:` matching the
  runtime-dir marker;
- `10.43.0.10` and AXFR/auth-zone/allow-transfer are rejected;
- `forward-first: yes` iterative fallback is rejected.

## Split-horizon names and active-edge routing

The same validated SOPS `context_edge_routes` table drives both nginx
Host/SNI routing (`render-context-routes.py`) and Unbound local zones:

- For the overlay's own route domains, Unbound emits
  `local-zone: "<domain>." redirect` plus explicit `local-data` A records for
  the apex, portal labels and declared context hosts, answering the **active
  edge's own overlay address** for that overlay (`100.67.0.20` prod,
  `100.66.0.20` preprod, `100.68.0.20` testing). Dynamic hex-context/portal
  names fall through the same redirect zone. HTTP[S] continues to use the
  `context_edge_routes` Host/SNI table so nothing in the DNS name set drifts
  from the TLS/HTTP route set.
- Domains belonging to the other two overlays are emitted as
  `local-zone: "<domain>." refuse`, so a query on one overlay can never resolve
  another overlay's context names through this edge.

## Per-cluster k3s DNS endpoints and failover

Every k3s cluster keeps its in-cluster CoreDNS `kube-dns` ClusterIP
`10.43.0.10`; that address is local to each cluster and is not used by the
edge Unbound configs. To give each cluster a distinct overlay-facing endpoint,
`profiles/nixos/containers/coredns.nix` maps the CoreDNS container port 53 to
a per-cluster `hostPort` on each server's overlay (from
`profiles/nixos/containers/k3s-clusters.nix`):

| Cluster | Per-cluster host port | Overlay endpoints (failover order) |
| --- | --- | --- |
| `prod` | `15353` | `100.67.0.23@15353`, `100.67.0.24@15353` |
| `preprod` | `15354` | `100.66.0.21@15354`, `100.66.0.22@15354` |
| `testing` | `15355` | `100.68.0.21@15355`, `100.68.0.22@15355` |

Unbound forwards `cluster.local.` to its own overlay's endpoint list only, with
`forward-first: no`; no shared nft NAT/DNAT is used. If one cluster server is
down, Unbound tries the other endpoint of the same cluster. The per-cluster
ports (15353/15354/15355) are opened on each k3s server's firewall only on the
cluster's own Nebula overlay interface (`networking.firewall.interfaces.<flannelInterface>`),
never in the global allowed-port list, and are never cross-wired between
overlays (the renderer rejects another overlay's endpoint appearing in an
instance).

## External names: allowed upstream or refuse

`allowedUpstreams` defaults to the configured public resolvers `1.1.1.1` and
`9.9.9.9` from `local.edgeDns.upstreams`. Unbound forwards `.` to exactly that
list with `forward-first: no`. If the list is empty the renderer emits
`local-zone: "." refuse`, so external names fail closed instead of recursing to
root servers. External DNS therefore depends only on the configured allowed
upstream list, never on another overlay's cache or a cluster CoreDNS.

## Knot separation (public :53 / DNSSEC / AXFR unaffected)

`s-delta/dns.nix` keeps Knot's authoritative public listeners on the public
IPv4/`v6` `@53` addresses and preserves its DNSSEC signing, keystore restore,
zone rendering and AXFR transfer ACL. The old preprod-overlay `:53` listener
conflicted with the new preprod Unbound listener, so Knot's overlay-bound
dynamic-update listener moves to `100.66.0.20@5354` (firewall TCP/UDP 5354);
the update ACL remains scoped to the cluster/overlay sources. Port 53 on
`100.66.0.20` belongs only to Unbound. The public Knot `:53` listeners, DNSSEC
records and provider AXFR are untouched.

## Host resolver fix and `.20` hostname

`s-delta/network.nix` no longer sets global `services.resolved` `DNS =
10.43.0.10` / `Domains = ~cluster.local`. Normal host resolution stays on
DHCP/public DNS. A dedicated oneshot unit `s-delta-k3s-dns-resolver.service`
creates a dummy `k3s-dns` link and scopes only `~svc.cluster.local` and
`~cluster.local` to the preprod overlay CoreDNS endpoints
(`100.66.0.21:15354`, `100.66.0.22:15354`) with default-route disabled. Thus
external host DNS keeps working when preprod CoreDNS is down; only
cluster-local names depend on it.

The s-delta preprod `.20` hostname is resolved through the host resolver
(`networking.hosts`: `100.66.0.20` -> `s-delta`, `s-delta.preprod`), not by
adding a mesh DNS listener or changing mesh lighthouses/certs. The mesh
lighthouse/member ports remain 4255/0 with the three overlay lighthouse ports
4242/4246/4247.

## Rollback and safety

- No live reboot/switch is performed by this change; deployment is an operator
  `nixos-rebuild boot`/switch to a generation containing these units.
- Rollback: boot/switch back to the previous system generation (Knot's
  previous config and global host resolver behavior return with it), or disable
  `local.edgeDns.enable` so the three render/Unbound units are removed and stop
  referencing `edge_dns_routes`. The previous generation remains bootable; the
  public nginx/Knot/etcd state directories are not modified by the rollback.
- The edge DNS renderer writes config atomically and removes stale config on
  failure; a missing/empty SOPS `context_edge_routes` fails the render unit
  closed, so Unbound cannot start on a stale or partial config.
- No protected `prod-network/` paths, secrets values, SSH grants or prod pins
  are touched.

## s-gamma approval gate and hermetic/shadow mode

`s-gamma` imports `edge-ingress` and `edge-dns`, but `local.edgeDns.enable` is
false there: no live Unbound listener is rendered or activated on `s-gamma`
without explicit current operator approval. The renderer supports a `shadow`
mode that only accepts loopback-scoped, distinct listeners/access-control and
is exercised hermetically; `scripts/test-edge-dns.py` also asserts the
s-gamma configuration has no enabled edge-dns units.

## `p0-edge-ingress-context-dns` audit result

The earlier `p0-edge-ingress-context-dns` job predates the Unbound design
rewrite and failed after an interrupted worker restart. Audit result:

- No earlier edge-DNS Unbound/systemd module or per-overlay config exists on
  the tree; the only reusable pieces are the existing
  `context_edge_routes` SOPS table, the public nginx/SNI/Host renderer and the
  s-delta/s-gamma edge-ingress wiring, which were extended (shared
  `edge_routes.py` validation) rather than duplicated or replaced.
- There is no plain nft DNS redirect to preserve; none was added.
- A live residue unit `edge-context-dns-firewall.service` shows as
  `not-found active (exited)` on s-delta (inert, not a loaded firewall rule);
  it is reported here and not duplicated. No protected or public DNS listener
  was changed by that residue.

## Verification and live/staging probes

Hermetic test (real Unbound processes on loopback, mock cluster/external DNS,
no secrets/real domains):

```
$ python3 scripts/test-edge-dns.py
test-edge-dns: PASS (per-overlay Unbound listeners/config/cache/state isolation, active-edge split-horizon, cluster endpoint failover, allowed-upstream/refuse, no AXFR, Knot separation, host resolver fix, mesh non-regression, s-gamma gated)
```

The test proves: three distinct listeners bound only to their overlay
addresses/access-control; independent caches and state directories; local
active-edge/context names answer the edge overlay address; other overlay
domains are refused; `*.svc.cluster.local` resolves only through the matching
cluster endpoint with failover; allowed-upstream forwarding and empty-upstream
refusal; fail-closed negative renderer mutations; mesh/port non-regression;
no AXFR/views dependency; and knot/host-resolver eval checks. It also evaluates
the real Nix module via `s-gamma.extendModules` (enable+shadow) and
`s-delta.extendModules` (shadow) and renders prod/preprod/testing from those
actual module specs, asserting distinct loopback listener addresses and ACLs,
no live/etcd address preference in shadow mode, and that duplicate/non-loopback
ACLs still fail validation.

Other verification run on this tree:

```
$ python3 scripts/test-edge-switch.py
test-edge-switch: PASS (active s-delta, shadow s-gamma, shared overlay routes, deterministic switch/rollback, SOPS-only deploy target)
$ bash scripts/check-k3s-contexts.sh
check-k3s-contexts: PASS (normalized realization, Multus/Cilium/Kyverno/Capsule, per-context isolation/backup/ingress, fail-closed negatives)
check-k3s-contexts: PASS (all k3s servers render context platform; node preflight/fence; offline prod supply)
$ bash scripts/check-k3s-clusters.sh
check-k3s-clusters: PASS (prod + preprod + testing isolated external-etcd/Nebula overlays, s-delta tri-member, edge capability, snapshots/backup)
etcd snapshot restore hermetic test passed
offsite backup hermetic test passed
$ python3 scripts/check-nebula-routing.py
check-nebula-routing: PASS (3 environment domains routed to their own overlay, preprod/testing SOPS domain ownership matches routes, shared domains/web retired, s-gamma edge route table identical)
$ bash scripts/check-sops-encrypted.sh
sops encryption check passed (120 secrets file(s))
$ nixpkgs-fmt --check <touched .nix files>
0 / 11 would have been reformatted
$ nix-instantiate --parse <touched .nix files>
parse_ok (all exit 0)
```

Targeted eval observed:

```
nix eval ... .#nixosConfigurations.s-delta.config --apply ...
-> edgeDns.enable=true shadow=false units=edge-dns-render-{preprod,prod,testing},edge-dns-unbound-{preprod,prod,testing}
-> listeners: preprod 100.66.0.20@53, prod 100.67.0.20@53, testing 100.68.0.20@53
-> resolved.Resolve has no 10.43.0.10 / no cluster domain; k3sDnsScoped=true; knotPreStartHasPublic53=true; knotPreStartHasUpdate5354=true
-> hosts: 100.66.0.20 -> s-delta, s-delta.preprod
shadow eval (actual Nix module):
-> s-gamma extendModules enable+shadow and s-delta extendModules shadow both render shadow=true with
   preprod 127.0.70.10@53 / 127.0.70.0/24, prod 127.0.71.10@53 / 127.0.71.0/24,
   testing 127.0.72.10@53 / 127.0.72.0/24 (no 100.x address)
k3s server firewall eval:
-> s-k3s-sigma: nebula.preprod iface allows 15354 only; global tcp/udp omit 15354
-> s-k3s-sigma-prod: nebula.prod iface allows 15353 only; global tcp/udp omit 15353
-> s-k3s-sigma-testing: nebula.testing iface allows 15355 only; global tcp/udp omit 15355
```

Read-only live s-delta probes (sanitized; addresses redacted except private
overlay addresses):

```
ssh ... 'systemctl is-active ...; resolvectl ...; getent hosts ...; ss ...; dig ...'
-> edge-dns-unbound-{prod,preprod,testing}=active, edge-dns-render-{prod,preprod,testing}=active, knot=active, nginx=active, k3s=active
-> listeners 100.67.0.20:53=ok, 100.66.0.20:53=ok, 100.68.0.20:53=ok, 100.66.0.20:5354=ok; mesh 100.64.0.20:53 absent
-> Knot public :53 SOA +dnssec -> RRSIG present, NOERROR; AXFR from probe source denied; public IPv4/IPv6 :53 listeners present
-> k3s-dns: 100.66.0.22:15354 100.66.0.21:15354, domains ~svc.cluster.local ~cluster.local, default-route no
-> external getent/resolvectl example.com ok; resolvectl cluster.local unavailable while external still resolves; getent s-delta -> 100.66.0.20
-> public smoke: HTTP 301, HTTPS 404 with TLS handshake; ports 80/443/465/993/25/143/587 listening
```

Testing-lane duplicate check: `agent-queue/testing-queue.json` is empty
(`{"tasks": []}`); `s-testing-lowprio` VM is inactive; no existing
`p0-edge-ingress-context-dns` per-overlay edge DNS implementation existed on
this branch.

Read-only s-delta probes (sanitized; no rebuild performed):

- `edge-dns-unbound-{prod,preprod,testing}.service` and
  `edge-dns-render-{prod,preprod,testing}.service` are active; `knot` stays
  active with public `:53` (DNSSEC RRSIG on public SOA query, NOERROR) and
  preprod update port `5354`; AXFR from the probe source was denied (ACL not
  opened). Unbound listeners are present exactly on
  `100.67.0.20:53`, `100.66.0.20:53`, `100.68.0.20:53` and no
  `100.64.0.20:53` mesh listener exists.
- `resolvectl status` shows a `k3s-dns` link with
  `~svc.cluster.local ~cluster.local`, DNS endpoints on overlay port `15354`
  and `Default Route: no`; the global resolver has no `10.43.0.10` and no
  cluster-local domain, and `getent hosts s-delta` resolves via the `/etc/hosts`
  `100.66.0.20` entry. `resolvectl query example.com` succeeds while the
  cluster-local query fails/unavailable, proving external host DNS does not
  depend on CoreDNS.
- Public edge smoke: nginx/Knot/k3s active; HTTP localhost returns 301,
  HTTPS returns 404 with TLS handshake, and public listeners for 80/443 and
  mail ports 25/143/465/587/993 remain present (addresses redacted).
- `scripts/test-edge-switch.py` still proves active s-delta / shadow s-gamma
  ports and deterministic switch/rollback.

No live `s-gamma` change was made; no `nixos-rebuild` was run in this segment.
