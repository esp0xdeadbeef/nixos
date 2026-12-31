# Pre-prod FireBounty live run — environment blocker (2026-12-31)

The live external pre-prod exercise (real Intake/scope-approval via the
deployed staging admin-app, calm mitmproxy browsing of `https://firebounty.com/`
and slow low-rate nuclei **through the pre-prod VLAN4 VPN egress**, with the
dated record on the client's protected data path) cannot be executed from this
`s-agents` VM: the preprod cluster and its admin-app are unreachable and the
VLAN4 VPN egress interface is not attached.

## Probes (run 2026-12-31 from s-agents, uid 1000)

- staging admin-app URL (decrypted `secrets/k3s-cluster-staging.yaml`
  `domains`, `admin.<domain>`):
  `curl -sS -o /dev/null -w 'http=%{http_code}' https://admin.<preprod-domain>/`
  -> `http=504`
- preprod k3s API endpoints:
  `for h in 100.66.0.20 100.66.0.21 100.66.0.22; do ... /dev/tcp/$h/6443 ...`
  -> `100.66.0.20:6443 unreachable`, `100.66.0.21:6443 unreachable`,
  `100.66.0.22:6443 unreachable`
- VLAN4 VPN egress:
  `ip -4 addr show vlan4` -> no `inet` (0 addresses);
  `ip route | grep 10.11` -> no route (0)
- sudo: `/run/current-system/sw/bin/sudo must be owned by uid 0 and have the
  setuid bit set` (cannot attach the egress or reach the routing namespace).

## What was still delivered (guarded, dated, hermetically verified)

- scripts/preprod-firebounty-daily.py — dated once-per-UTC-day launch ledger
  with atomic exclusive guard, phase A $5 / daily $10 hard budget ledger
  fail-closed on unpriced/substituted models, scope hash/expiry and RoE
  validation, VLAN4/tun0 egress + mitmdump + slow low-rate nuclei command
  builders, excluded-foreign-host metadata, cited NOT-applicable analysis,
  honest findings/no-findings.
- scripts/test-preprod-firebounty-leakage-guard.py — public-reference corpus
  client-data guard with injected-fixture proof.
- scripts/test-preprod-firebounty-portal-flow.py — real admin_app
  Intake/scope-approval flow in-process.
- Job artifacts: dated dry-run ledger/record, RAG analysis with citations.

`python3 scripts/preprod-firebounty-daily.py --selftest` -> PREPROD FIREBOUNTY
SELFTEST PASSED; both test scripts PASS.
