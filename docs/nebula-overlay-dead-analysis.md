# Nebula mesh overlay dead path analysis and prevention

Scope: `nebula.mesh` (`100.64.0.0/24`), lighthouses `100.64.0.1`
(`s-nebula`, neon site) and `100.64.0.2` (`s-nebula-cobalt`). All addresses
below are RFC1918 / ULA / Nebula overlay addresses; public addresses and
secrets are redacted.

## Observed state (2026-12-31, read-only)

- `s-agents` (`100.64.0.19`, VM on `s-sigma`): `nebula-mesh.service` active,
  `nebula.mesh` `mtu 1300`, firewall all-any, `lighthouse.hosts` and `relay`
  = both lighthouses, `static_host_map` entries for both. Journal since boot
  is a continuous cycle of `Handshake message sent` -> `Handshake timed out`
  to the `100.64.0.2` endpoints (`10.2.20.2:4242`, cobalt public endpoint);
  zero `Handshake message received`.
- `s-sigma` (`100.64.0.16`): `nebula-mesh` active; the same cycle from its
  side to cobalt; for `l-esp` it logs
  `Failed to write outgoing packet ... certName=l-esp error="sendto: network is unreachable" udpAddr=[fd42:dead:beef:230:...]:50778`
  (IPv6 ULA underlay address that `s-sigma` has no route to), and at
  03:33:44 (inside the 03:33-04:45 prod router rollout window)
  `Tunnel status ... certName=l-esp tunnelCheck="map[method:active state:dead]"`
  plus the same dead tunnel status for `beacon` and `s-agents`.
  `s-sigma` answered only `s-agents` handshakes over the local underlay.
- `s-agents`: `ping 100.64.0.1` ok, `ping 100.64.0.16` ok, SSH to
  `100.64.0.16` ok; `ping 100.64.0.2` and `ping 100.64.0.10` fail; SSH to
  `100.64.0.1` fails.
- Lighthouse endpoint comparison (from `s-agents`): the `100.64.0.1` public
  endpoint in the rendered `static_host_map` matches the current WAN IPv4;
  the `100.64.0.2` (cobalt) public endpoint does **not** match the current
  WAN IPv4. UDP sends to both `100.64.0.2` endpoints are accepted by the
  kernel (no ICMP error) but no handshake reply ever arrives.
- `l-esp` is not reachable from the mesh: `s-sigma` has a stale IPv6 ULA
  underlay path for `l-esp` and reports the tunnel dead; `l-esp` itself only
  logs handshake timeouts to the configured static endpoints.

## First wrong owning layer

1. **Lighthouse/endpoint layer (config/secret)**: the cobalt lighthouse
   `100.64.0.2` public endpoint (`nebula-cobalt-lighthouse-public-ip` SOPS
   placeholder in `profiles/nixos/network/nebula-mesh.nix`) is stale: the
   current WAN IPv4 differs from the configured endpoint. Cobalt runs as a
   roamed VM behind DHCP-ish WAN addressing, so the public endpoint drifts.
   Every non-lighthouse member pins that endpoint in `static_host_map`, so
   the second lighthouse cannot answer.
2. **Underlay path layer**: `s-sigma` keeps a stale IPv6 ULA underlay address
   for `l-esp` (`sendto: network is unreachable`); `l-esp` roams over a
   dynamic underlay. This is not caused by the prod router rollout (the
   router VM is not in the mesh path of the hypervisor hosts); the rollout
   window only marks when the dead state was first logged on `s-sigma`.
3. **Monitoring gap (root cause of the outage lasting)**: no per-machine
   status check detected dead overlay peers or a stale lighthouse public
   endpoint, so both stayed undetected.

## Declarative fix

- `nixos/server/nebula-overlay-check.py` + `nebula-overlay-check` package in
  `profiles/nixos/network/nebula-mesh.nix`: fail-closed check that (a) pings
  configured overlay peers and reports dead paths, and (b) compares the
  public IPv4 endpoint of a lighthouse that shares the host's own site LAN
  (its private underlay answers) with the current WAN egress IPv4s from the
  HTTP resolvers, failing closed when discovery fails. A lighthouse on a
  different WAN is NOT compared to the local host WAN (multi-WAN false
  positive); only its overlay handshake decides health. Output is redacted
  (`<addr>`); empty output means healthy.
- Wired as the `nebula-overlay` check in `local.mail.statusReport.checks` on
  `s-agents` and `s-sigma`, so failures flow through the existing
  `secret-alert-mail --issue-mailbox-only` path with redacted evidence.
- Operationally: rotate the cobalt public endpoint in SOPS
  (`nebula-cobalt-lighthouse-public-ip`) when the WAN IPv4 changes, then
  reload `nebula-mesh` on members (sops template restart). `l-esp` needs its
  roaming underlay re-established (its underlay port changes); the check
  fails closed until it does.

## Recovery / prevention procedure

1. Run `nebula-overlay-check --selftest` (hermetic: fails on stale endpoint
   + dead peer, passes healthy and healthy multi-WAN topology, fails closed
   on WAN discovery failure).
2. Run `/run/current-system/sw/bin/nebula-overlay-check` on `s-sigma` and
   `s-agents`; any output is a failure.
3. Rotate stale lighthouse endpoints in SOPS from the declarative source
   (never commit plaintext); reload/restart `nebula-mesh` on members.
4. The `mail-status-report` timer alerts on failure with redacted detail.
