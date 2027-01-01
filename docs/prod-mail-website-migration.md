# Production mail and website migration from s-gamma into k3s

This runbook covers the cutover of the production mail and website workloads
from the legacy `s-gamma` host into the production k3s cluster, with `s-delta`
used as the rehearsal edge first. Concrete domains, addresses, mailbox names,
paths with user data and secret values stay in SOPS/runtime files; nothing in
this document or the scripts prints them.

## Invariants

- No mail content is read into agent context or logs. State is moved as an
  encrypted tar stream over SSH/Kubernetes API (TLS) and logs only counts,
  bytes and aggregate manifest digests.
- No dual writer: the source mail units are stopped and the target mail
  Deployment is scaled to zero before the final sync.
- Outbound mail leaves only through the `s-gamma` relay over the cluster's
  Nebula overlay. The cluster never delivers directly to the internet and has
  no fallback to `s-delta`; if the relay is down, mail stays queued.
- Old `s-gamma` state, configuration and queue stay intact until the cutover
  has observed stability and the operator approves cleanup.
- Protected `prod-network/prod/` and `prod-network/current/` paths are never
  edited by this work.
- URS-82/83 (clean production mail path, no public egress from the prod
  cluster), URS-85/86/87 (agent boundary, reversible cutover, baseline
  regression checks) apply.

## Baseline (captured before changes)

- `s-gamma`: nginx, postfix, dovecot, knot and rspamd active; mail spool and
  DKIM state on persisted `/var/...` paths; website served by the legacy host
  web profile.
- Production k3s cluster: control plane and Longhorn running, but only the
  maintenance `home-page` workload and no mail Deployment/PVC yet.
- Shared/preprod k3s cluster: rehearsal mail Deployment exists on a Longhorn
  PVC; it is not the production mailbox data.
- DNS: the registrar/provider is authoritative and signs the zones
  (`docs/registrar-panel-blocker.md`); our knot serves a projection of the
  encrypted `dns_inventory` in `secrets/s-delta.yaml`. The inventory was
  reconciled to the minimal intended RRset shape (apex A/AAAA/MX/SPF,
  `*` CNAME, DMARC, DKIM, `_25._tcp` TLSA, NS) and now matches the live
  `s-gamma` mail leaf certificate SPKI and DKIM public key.
- Validated dry-run DNS plans against the live authoritative servers:
  - record replacement plan: 6 actions (`TLSA` x3, `DKIM TXT` x3); the live
    provider still publishes a stale TLSA pin and a stale DKIM record;
  - cutover-TTL plan (`--cutover-ttl 60`): 6 replacements plus 18 TTL changes;
  - NS/SOA/DS/DNSSEC records are never planned for modification.
  The registrar panel cannot be edited with the current SOPS material; the plan
  files are generated mode 0600 and an operator applies them per record (or
  adds a narrowly scoped DNS API token for this zone in SOPS).

## Tooling

- `scripts/mail-state-migration.py` — encrypted file-level state copy with
  manifest verification and quiesce/restore controls.
  - state paths: `var/vmail`, `var/dkim`, `var/lib/postfix`,
    `var/lib/dovecot` (preserve ownership, ACLs, xattrs;
    `tar --numeric-owner --xattrs --acls`; Postfix queue
    `private/pid/public` runtime files are excluded from both tar and
    manifest); `--pod-node <node>` pins the short-lived migration pod to a
    chosen node when a cluster node has local disk trouble;
  - `seed` copies while the source serves, with the target writer stopped;
  - `final-sync` refuses unless source `postfix/dovecot/rspamd` are inactive
    and the target writer is scaled to zero, wipes the target state, streams
    the final tar and checks an aggregate metadata+content manifest;
  - `verify` re-runs the manifest comparison;
  - `restore-source` scales the target to zero and starts the old source
    units for rollback;
  - the short-lived migration pod mounts the same `mail-data` PVC; the mail
    image must include `gnutar`, `gzip`, `acl`, `attr` and `python3` and the
    Deployment must mount the PVC at `/var/dkim` as well.
- `scripts/dns-delta-plan.py` — validates/canonicalises the inventory, compares
  it with the live authoritative zone (wildcard-expanded answers are ignored),
  writes an old→new plan and exact rollback record set, verifies TLSA against a
  supplied certificate, and supports per-record apply via `--apply-cmd` (one
  action JSON per stdin line; command output is discarded).
- `scripts/prod-mail-website-monitor.py` — sanitized DNS/DNSSEC/HTTPS/TLS/
  mail-port/DANE monitor; output uses zone indices only and can append JSONL.
- Hermetic self-tests:
  ```sh
  python3 scripts/mail-state-migration.py selftest
  python3 scripts/dns-delta-plan.py --selftest
  python3 scripts/prod-mail-website-monitor.py --selftest
  ```

## Rehearsal on s-delta / staging first

1. Deploy the rehearsal cluster/edge generation to the staging path and run
   the hermetic tests above plus `scripts/check-k3s-clusters.sh`.
2. Use staging/synthetic mailbox sets and a staging PVC copy; never point the
   rehearsal MX at the live production mailboxes. Exercise:
   - SMTP inbound (25), submission auth (587/465) and IMAP/IMAPS (143/993);
   - DKIM signing, SPF/DMARC checks, DANE/TLSA on mail TLS;
   - website HTTPS, HTTP→HTTPS redirect, HSTS/CSP/X-Frame/X-Content-Type,
     `/voorwaarden/`, `/.well-known/security.txt`, contact form behavior and
     privacy page;
   - negative tests: final-sync refused while source units are active;
     final-sync refused while target writer is active; invalid DNS records
     (duplicate SPF, malformed TLSA, old `_domainkey o=~`) rejected; relay
     unavailable leaves mail queued and never falls back to s-delta; cluster
     egress is not used for SMTP delivery.
3. Roll back the rehearsal (stop staged pods, restore previous test state) and
   record evidence before touching production.

## Production cutover

1. Build and deploy the production k3s generation (mail Deployment + PVC with
   `/var/dkim`, production mailbox sets and least-privilege SOPS recipients,
   website workload) while `s-gamma` keeps serving production.
2. Prepare the staging/seed copy of the mail PVC with
   `mail-state-migration.py seed` (target writer stopped). Verify source and
   target manifests match.
3. Lower DNS TTLs with a per-record plan (`--cutover-ttl 60`) and check
   `scripts/check-dns-records.sh` plus authoritative/public/DNSSEC checks.
   Apply only the validated record plan; keep the rollback JSON.
4. Confirm dual-edge ingress works (s-gamma and s-delta) for HTTP/TLS and mail
   ports, with valid ACME certificates and SNI/TLSA records.
5. Cut over mail:
   - quiesce source (`postfix`, `dovecot`, `rspamd`) and target writer;
   - run `final-sync` and require manifest match;
   - scale the production mail Deployment to 1 and verify SMTP/IMAP auth,
     outbound relay via `s-gamma` only, queue behavior with relay unavailable,
     and no direct cluster egress.
6. Cut over website: switch the production edge/domain route to the cluster
   workload, verify `prod-mail-website-monitor.py --all`, then apply any
   remaining DNS record delta per record and check DNSSEC/mail/web tests.
7. Deploy via the operator-visible `nixos-rebuild` rollout path (for k3s
   guests: activate the hypervisor generation to admit the candidate and use
   `vm-rollout`; never run `nixos-rebuild switch/boot` inside a nixos-shell
   VM). Keep the previous generation for rollback.

## Monitoring and rollback

- Continuous monitor: run `prod-mail-website-monitor.py --all --jsonl
  <sanitized-audit-file>` on a timer; inspect mail queue, auth/DKIM/SPF/DMARC/
  DANE/TLSA, TLS/ACME, website health and relay path (s-gamma only).
- Rollback: stop the target mail writer, restore the `s-gamma` units with
  `mail-state-migration.py restore-source`, restore the previous edge/web
  generation via `nixos-rebuild` rollback, apply the saved DNS rollback record
  set per record (or revert the edge record changes), and verify source mail
  and website health. Never delete old `s-gamma` state/queue during rollback.

## Cleanup

Remove old `s-gamma` mail/website state and temporary rehearsal resources only
after explicit stability evidence over an observed window and operator
approval. Record filename/timestamp/verification results without secret values.
