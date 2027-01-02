# cobalt-clients-vpn IPv6 egress flap — root-cause analysis

Scope: the production `cobalt-clients-vpn` tenant/plane served by `s-nodus`
(`100.64.0.18`): `10.2.31.0/24` + `fd42:dead:beef:231::/64`, the two provider
exits `core-vpn-onyx` / `core-vpn-opal` (WireGuard, `overlay-onyx` /
`overlay-opal`, modeled MTU 1320) and the `upstream-selector` ECMP members.

All addresses below are RFC1918 / ULA / Nebula overlay / documentation
(`2001:db8::/32`) values.

## Symptom

IPv4 works while IPv6 egress has been observed working and failing at
different times. A one-shot "it works now" probe cannot see this: the
failure is **flow- and path-dependent**, not a static "IPv6 is off" state.

## Findings

### 1. The modeled sub-Ethernet TCP MSS clamp is not rendered (FS-410/FS-470)

The CPM computes the modeled clamp set per runtime target in
`src/cpm/ControlModule/runtime-targets/finalize.nix`:

```
clampMssInterfaces =
  builtins.filter (iface: isInt (iface.mtu or null) && iface.mtu < 1500) ...
```

For the production cobalt intent/inventory the value exists:

```
nix eval ...control_plane_model.data.esp0xdeadbeef.cobalt
  .runtimeTargets."esp0xdeadbeef-cobalt-core-vpn-onyx".clampMssInterfaces
-> [ "overlay-onyx" ]
```

but the canonical projection (`src/cpm/canonical-runtime-targets.nix`) only
publishes `services`, `advertisedRoutes`, `natIntent`, `forwardingIntent`
(plus the structural fields) and **drops** `clampMssInterfaces`. The
forwarding rules the same model publishes carry `applyTcpMssClamp = true`
for the selector→overlay handoff, and the pinned renderer's emitter
(`s88/ControlModule/firewall/emission/render-ruleset.nix`) accepts
`clampMssInterfaces` / `clampMssMtuByName` and would emit the mangle chain:

```
table inet mangle {
  chain forward {
    type filter hook forward priority mangle; policy accept;
    oifname "overlay-onyx" tcp flags syn tcp option maxseg size set rt mtu
    iifname "overlay-onyx" tcp flags syn tcp option maxseg size set rt mtu
  }
}
```

but neither the pinned renderer's `firewall/default.nix` nor its
`render/containers/firewall.nix` passes the modeled set to the emitter, and
the pinned renderer never reads `applyTcpMssClamp`.

Measured (rendered `s-nodus`, pinned cobalt-prod inputs, no lock rewrite):

```
nix eval --no-write-lock-file --no-update-lock-file \
  .#nixosConfigurations.s-nodus.config.containers.core-vpn-onyx \
    .config.networking.nftables.ruleset --raw | grep -c maxseg
-> 0
```

With the owning-layer fix applied (see below), the same eval yields the
mangle table and `maxseg` lines.

Why this is intermittent for IPv6: the tunnel MTU is 1320 (Ethernet client
segment 1500). A client SYN crossing the tunnel keeps the Ethernet-sized
MSS, the encapsulated segment exceeds 1320 and is dropped by the provider
side. ICMPv6/PMTU discovery then depends on the provider path: small
requests (ping, DNS) pass, bulk TCP over IPv6 stalls, and whether a given
flow recovers depends on PMTU discovery timing/caching — so the plane
"works sometimes". IPv4 is less affected because the v4 path's PMTU
behavior differs and the MTU clamp is the modeled requirement for the
same tunnel on both families.

### 2. Provider-exit lane health is not wired to the realized lane (FS-483/FS-470)

The WireGuard renderer's `healthService`
(`network-renderer-wireguard/s88/ControlModule/tunnel-runtime.nix`) defines
`wireguard-provider-health` **without** `wantedBy`, so it is never started
by `multi-user.target`; `enableHealthCheck` is `true` in the cobalt
provider contract (`services.healthCheck.interval = 30s`). The unit is
installed but inactive, so a dead provider tunnel is never withdrawn from
the BFD-gated ECMP tables 1007/1008 on `upstream-selector`: flows hashed to
the dead member are black-holed — again flow-dependent, so IPv6 works for
some flows at some times and fails for others.

The health script also targets `lan = "up-sel"` from the inventory provider
contract, while the rendered container interface is `upst-sele` (the
realized run-time name), so even a started unit's `ip link set <lan> down`
would hit a non-existent interface. And it treats *either* family answering
as healthy, so an IPv6-only provider failure never withdraws the lane.

## First wrong owning layer

Not the host profile. The owning layer is the pinned network-* inputs:

1. `network-control-plane-model`: `canonical-runtime-targets.nix` must
   publish the modeled `clampMssInterfaces` it computes in `finalize.nix`.
2. `network-renderer-nixos`: `firewall/default.nix` and
   `render/containers/firewall.nix` must hand `clampMssInterfaces` from the
   runtime target to the emitter (the emitter already supports it).
3. `network-renderer-wireguard`: `healthService` must be started
   (`wantedBy`) and must resolve the contract's `interfaces.lan` to the
   realized lane interface, probing every configured family.

Local branches carrying exactly these fixes exist in the sibling checkouts:

```
network-control-plane-model  agent/p0-cobalt-vpn-ipv6-egress-fix  5189a7c
network-renderer-nixos       agent/p0-cobalt-vpn-ipv6-egress-fix  eb1bfd6b
```

and with both in place the rendered `s-nodus` ruleset contains the clamp:

```
nix eval ... .containers.core-vpn-onyx.config.networking.nftables.ruleset
  | grep -n maxseg
-> iifname "overlay-onyx" tcp flags syn tcp option maxseg size set rt mtu ...
```

## Why this cannot be landed from the nixos repo

The nixos flake pins both inputs by `github:` rev; the fix revs are not on
the GitHub main and are not fetchable:

```
nix flake metadata github:esp0xdeadbeef/network-control-plane-model/5189a7c...
-> HTTP error 404
nix flake metadata github:esp0xdeadbeef/network-renderer-nixos/eb1bfd6b...
-> HTTP error 404
git ls-remote origin | grep -c cobalt   # both repos
-> 0
```

A local `path:`/`git+file://` pin is refused by `scripts/check-flake-lock-paths.sh`
and is not a real deployable pin. Editing the nixos host profile to add a
mangle table (`cobalt_mss_clamp`) or to patch the health unit would be a
downstream workaround — the task's post-check rejected exactly that
(`attempt 1798819974`, post-check: "the fix is implemented entirely in the
host profile ... rather than in the owning layer").

The live target is also unreachable for the required telemetry/real-host
check:

```
ping -c1 -W2 100.64.0.18        -> 100% packet loss
ssh deadbeef@100.64.0.18 hostname -> Connection timed out
```

## HAT/FAT coverage added in this repo

`prod-network/testing/cobalt-sat-test.nix` now exercises the production
cobalt-clients-vpn plane on the rendered testing model (wired VPN tenant
and emulated Wi-Fi VPN client):

- repeated soak probes (IPv6 ping, DNS AAAA) over intervals;
- MSS clamp assertion on both provider cores, bulk HTTPS PMTU probe
  (`/big`, 6001 B), tunnel-MTU ping and oversized-ping rejection;
- selector lane flap/failover (`pcvous`/`pcvous-2` down/up) with IPv6 ECMP
  reconvergence and stale-state checks over both the v4 and v6 tables;
- intermittent-outage probe: IPv6 egress broken/restored across two cycles
  (must fail while broken and resume after each), plus post-outage soak.

Before (baseline, pinned inputs) the clamp probe fails:

```
CMD vpn tcp mss clamp present on core-vpn-onyx rc=1
RuntimeError: HAT FAIL nonzero rc 1 vpn tcp mss clamp present on core-vpn-onyx
```

After the owning-layer fix, the HAT passes (`HAT RUN_ID s2-fixed-clean3`,
`HAT PASS: ... modeled-VPN IPv4+IPv6 ... negative controls passed`).
