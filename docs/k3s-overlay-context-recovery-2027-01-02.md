# k3s prod/preprod/testing overlay recovery (2027-01-02, sanitized)

Recorded by `p0-k3s-prod-preprod-overlay-context-recovery`. No secret values,
public addresses or domains are included. Addresses quoted are Nebula
overlay/private ranges only (`100.66.0.0/24` preprod, `100.67.0.0/24` prod,
`100.68.0.0/24` testing, `100.64.0.0/24` mesh).

## Root causes fixed in this change

1. **Prod etcd peer transport over `nebula.prod` timed out** because forwarded
   UDP flows through the VLAN4/5/6 VPN egress containers stay pinned in
   conntrack as `[UNREPLIED]` with the tun's stale masquerade address: a
   tunnel reconnect never re-NATs them and the peer's reply can never match.
   Nebula handshakes and the three-member etcd peers are UDP, so one stale
   entry makes the prod etcd peer path (2380/12380, nebula 4246) time out
   until it ages out. Live counts on `s-router-vpn-egress` before the fix:
   `lan-to-vpn-vlan4 UNREPLIED=3`, `lan-to-vpn-vlan5 UNREPLIED=3`,
   `lan-to-vpn-vlan6 UNREPLIED=21`, `vpn-conntrack-sweep-tun0.timer=inactive`.

   Fix: a per-tun `mkVpnConntrackSweep` module
   (`nixos/virtual-machine/nixos-shell-vm/s-router-vpn-egress/start-vpn-egress-containers.nix`)
   installing `vpn-conntrack-sweep-tun{0,2,3}.{service,timer}` that removes
   only `[UNREPLIED]` UDP conntrack flows so handshakes restart on a fresh
   mapping; established UDP traffic is untouched.

2. **Preprod `s-k3s-sigma` sops crash-loop.** The preprod k3s guests derive
   their sops-nix age identity from `/persist/root/.ssh/id_ed25519`
   (`profiles/nixos/containers/k3s-guest.nix` `isPreprod` ->
   `sops.age.sshKeyPaths`), anchored in `.sops.yaml` as `s-k3s-sigma` /
   `s-k3s-sigma-95b6ee81`. `secrets/k3s-cluster.yaml` did not list either
   recipient, so `sops-install-secrets` aborted the whole manifest and
   `k3s-secret-preflight` / `k3s` failed. Fix: added both anchors to the
   `k3s-cluster.yaml` rule in `.sops.yaml`, re-encrypted with
   `sops updatekeys -y` (decrypted plaintext hash identical before/after),
   and added `check_family s-k3s-sigma` / `s-k3s-tau` assertions to
   `scripts/check-sops-recipients.sh`.

   Pre-fix reproduction:

   ```
   $ bash scripts/check-sops-recipients.sh; echo rc=$?
   [hook] sops: s-k3s-sigma key age1cl65... is not a recipient of secrets/k3s-cluster.yaml
   [hook] sops: s-k3s-sigma key age1k6ne... is not a recipient of secrets/k3s-cluster.yaml
   rc=1
   # post-fix (sops updatekeys applied): rc=0
   ```

## Declarative overlay/transport assertions

- `profiles/nixos/containers/etcd.nix`: assertion that every member of a
  cluster shares this member's overlay /24 (peer/client transport can only be
  over the cluster Nebula overlay). Negative-tested by moving a prod member to
  `100.64.0.24`: 1 failing assertion; restored -> 0.
- `scripts/check-k3s-clusters.sh`: etcd member subnet membership for all
  three clusters; s-delta listener/port ownership (overlay listen ports
  distinct from each other and from the `nebula.mesh` lighthouse port 4255
  and member port, all opened on the firewall) and rendered-Nebula checks
  (s-delta is `am_lighthouse: true`, own `tun.dev`, listen port equals the
  overlay port, no `static_host_map`). Negative-tested by setting the s-delta
  mesh lighthouse port to 4242: `check-k3s-clusters: FAIL: s-delta:
  nebula.mesh lighthouse port 4242 collides with an overlay listener`.

## Live verification (read-only probes, sanitized)

Prod etcd: all three members healthy and started (no learners):

```
endpoint health: <prod-sigma>:2379 healthy, <prod-tau>:2379 healthy, <prod-delta>:12379 healthy
member list: s-delta-prod started, s-k3s-tau-prod started, s-k3s-sigma-prod started
```

k3s prod servers active, local API reachable, nodes Ready:

```
systemctl is-active etcd.service k3s.service nebula-prod.service sops-install-secrets.service
  -> active / active / active / active
k3s kubectl get --raw /readyz -> ok (rc=0); curl -sk https://127.0.0.1:6443/readyz -> 401 (auth required)
k3s kubectl get nodes -> s-k3s-sigma-prod Ready control-plane, s-k3s-tau-prod Ready control-plane
```

Preprod and testing control planes active with nodes Ready:

```
s-k3s-sigma:         etcd/k3s/sops-install-secrets active; nodes s-delta, s-k3s-sigma, s-k3s-tau Ready
s-k3s-sigma-testing: etcd/k3s active; nodes s-k3s-sigma-testing, s-k3s-tau-testing, s-qnap-node Ready
```

s-delta overlay listeners / tun / lighthouses / peers (no 4242 vs 4255
collision):

```
systemctl is-active nebula-prod nebula-preprod nebula-testing nebula-mesh nebula-mesh-lighthouse -> active x5
UDP listeners: 4242 (preprod), 4246 (prod), 4247 (testing), 4255 (mesh lighthouse)
tun: nebula.preprod 100.66.0.20/24, nebula.prod 100.67.0.20/24, nebula.testing 100.68.0.20/24,
     nebula.mesh 100.64.0.20/24
cross-overlay FORWARD DROP rules present (overlays x other overlays + mesh)
rendered lighthouse configs: am_lighthouse true, own tun.dev, listen port = overlay port, no static_host_map
```

## Coordination / audit

- `p0-edge-unbound-per-overlay-dns` (state `running`) owns per-overlay Unbound
  and the per-overlay context DNS/HTTP[S] redirect. Its listeners are live on
  s-delta (`edge-dns-prod/preprod/testing` active, plus the public authoritative
  Knot :53); this change does not duplicate, replace or edit that
  implementation, adds no DNS listener and no nft DNS redirect.
- The earlier `p0-edge-ingress-context-dns` (state `failed`) residue
  `edge-context-dns-firewall.service` shows `not-found active (exited)` on
  s-delta; it is inert and owned by the edge task, reported here, not removed.
- `p0-s-nodus-nebula-cobalt-container` is unrelated; the mesh lighthouse port
  map (`100.64.0.1-.4`, 4242/4255) was not changed.

## Checks run on this tree

```
$ bash scripts/check-sops-recipients.sh; echo rc=$?   # rc=0
$ bash scripts/check-sops-encrypted.sh                # 120 secrets file(s) pass
$ bash scripts/check-k3s-clusters.sh                  # PASS (+ etcd-restore / offsite hermetic tests)
$ nixpkgs-fmt --check <changed .nix files>            # 0 would have been reformatted
$ shellcheck --severity=error scripts/check-sops-recipients.sh   # clean
```
