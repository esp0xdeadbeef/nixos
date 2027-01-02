# s-delta overlay recovery: declarative proof record

This record belongs to the s-delta overlay/context segment of
`p0-k3s-prod-preprod-overlay-context-recovery`. It contains no secret values,
public addresses or real domains; probe output is sanitized.

## Overlay emission (owned by this segment)

`s-delta` is the always-on lighthouse/relay and third etcd voter of all three
trust-zone overlays (`profiles/nixos/containers/k3s-clusters.nix`,
`profiles/nixos/network/nebula-clusters.nix`) while the fleet `nebula.mesh`
roles stay separate:

| Role | Unit | Listen port |
| --- | --- | --- |
| `nebula.preprod` overlay lighthouse/relay | `nebula-preprod.service` | 4242 |
| `nebula.prod` overlay lighthouse/relay | `nebula-prod.service` | 4246 |
| `nebula.testing` overlay lighthouse/relay | `nebula-testing.service` | 4247 |
| `nebula.mesh` member | `nebula-mesh.service` | ephemeral (0) |
| `nebula.mesh` lighthouse/relay | `nebula-mesh-lighthouse.service` | 4255 |

`nixos/server/s-delta/default.nix` pins the mesh lighthouse to UDP 4255 so the
preprod overlay can own 4242 without a collision. Evaluated config:
`overlayPorts = {preprod = 4242; prod = 4246; testing = 4247;}`,
`nebula-mesh-lighthouse.listenPort = 4255`,
`allowedUDPPorts = [53 4242 4246 4247 4255 8472]`; each overlay template has
`am_lighthouse = true`, empty `static_host_map`, `am_relay = true` with its own
relay address, and `tun.dev = nebula.<env>`; the mesh member template keeps the
four fleet lighthouse entries in `static_host_map` and relays.

Cross-overlay isolation: `nixos/server/s-delta/default.nix` drops FORWARD
between every pair of `nebula.prod`, `nebula.preprod`, `nebula.testing` and
`nebula.mesh` on both directions.

## Live proof (read-only, sanitized)

s-delta (overlay address `100.66.0.20` / `100.67.0.20` / `100.68.0.20`):

- Units active: `nebula-mesh`, `nebula-mesh-lighthouse`, `nebula-prod`,
  `nebula-preprod`, `nebula-testing`, `etcd`, `etcd-prod`, `etcd-testing`,
  `k3s`, `nginx`, `knot`, `edge-dns-unbound-{prod,preprod,testing}`.
- UDP listeners bound exactly once each: `*:4242`, `*:4246`, `*:4247`,
  `*:4255` (no mesh/overlay port collision).
- Per-overlay edge Unbound (edge task `p0-edge-unbound-per-overlay-dns`)
  listens on `100.67.0.20:53`, `100.66.0.20:53`, `100.68.0.20:53`; Knot keeps
  the public `:53` listeners on the public addresses. Each overlay resolver
  answers `status: NOERROR` for a root query.
- Public edge intact: nginx on `0.0.0.0:80/443` and `[::]:80/443`.
- Production etcd (from `s-k3s-tau-prod`): 3/3 endpoints healthy with all
  three members started; both k3s prod nodes `Ready control-plane`.

## Checks run

- `nix eval --no-write-lock-file .#nixosConfigurations.s-delta.config` overlay
  assertion: three distinct overlay lighthouse ports, mesh 4255 disjoint, all
  in firewall UDP ports.
- `python3 scripts/test-edge-dns.py` PASS, `bash scripts/check-k3s-contexts.sh`
  PASS, `bash scripts/check-k3s-clusters.sh` PASS (+ etcd snapshot restore and
  offsite backup hermetic tests), `python3 scripts/check-nebula-routing.py`
  PASS, `python3 scripts/test-edge-switch.py` PASS.
- `nix eval --no-write-lock-file .#nixosConfigurations.s-delta.config.system.build.toplevel.drvPath`
  evaluates.

## Coordination

`p0-edge-unbound-per-overlay-dns` owns the per-overlay Unbound instances,
cluster DNS endpoints, Knot preprod listener separation and host-resolver
scoping; this segment did not duplicate it. Its commit
`feat(edge-dns): dedicated per-overlay unbound edge dns` is merged into this
tree and the combined configuration evaluates and passes the edge DNS tests.
The earlier `p0-edge-ingress-context-dns` job failed after an interrupted
worker restart; no prior module existed on main, and the existing
`profiles/nixos/network/render-context-routes.py` and
`profiles/nixos/network/edge-ingress.nix` were extended rather than replaced.
