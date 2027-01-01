# Production mail/website migration status (sanitized)

No domains, mail addresses, public addresses, credentials or mail contents are
recorded here. All values referenced below stay in SOPS/runtime state.

## Completed preparation

- Production k3s cluster: both server VMs (`s-k3s-sigma-prod`,
  `s-k3s-tau-prod`) are `Ready`, with the external etcd datastore healthy.
  The server token secret restart list was corrected to only restart
  `k3s.service`; the tau-prod guest was rebuilt with a clean `/var/lib/rancher`
  server state after its old agent-only state was retired.
- Website workload: the prod `web` Deployment is `1/1 Running`, with 45
  Ingress hostnames generated from the SOPS domain list. Direct in-cluster
  Host-header checks against the prod ingress return `200` for `/`,
  `/.well-known/security.txt` and `/voorwaarden/`, with HSTS, CSP,
  X-Content-Type-Options, X-Frame-Options and Referrer-Policy present.
  The host-built web image was synced to both prod nodes; the tau-prod sync
  timer completed successfully.
- Mail workload: the prod `mail` Deployment renders and ran `1/1` briefly for
  image/config validation; its writer is now intentionally scaled to `0`
  while the seed copy is held on the PVC. The mail image, DKIM mount, rspamd
  runtime and s-gamma-only relay configuration are deployed in the generation.
- Mail state seed: `scripts/mail-state-migration.py seed` completed against the
  prod PVC pinned to `s-k3s-sigma-prod`. Source and target aggregate manifests
  matched (`entries=8502 files=4605 bytes=129600423`) at seed time. The source
  mail units were never stopped during seed. The migration manifest now ignores
  the same runtime Postfix queue paths (`private/pid/public`) as the tar stream,
  and supports `--pod-node` pinning for local disk trouble on a node.
- Relay path: prod nodes can reach the s-gamma relay listener on `2525` over
  the prod Nebula overlay; `smtp_fallback_relay` is disabled in the mail
  runtime config and host firewall rejects direct SMTP egress. The s-delta
  relay was removed earlier.
- `s-delta` edge rehearsal baseline (preprod cluster): preprod mail Deployment
  is `1/1 Running` behind the edge LoadBalancer; edge HTTPS route checks return
  `200` for preprod and prod environment routes with valid TLS; all five public
  mail ports answer; TLS 465 and 993 certificate verification passed for the
  preprod mail host; SMTP and IMAP authentication passed for the synthetic
  preprod test account through the edge; submission accepted a synthetic
  message. Edge SMTP submission on 587 is plaintext (`smtpd_tls_security_level=none`)
  while 465 terminates TLS at the edge, matching the current mail module.
- Negative checks:
  - `mail-state-migration.py final-sync` refused while s-gamma mail units were
    active (`refusing final-sync: source mail units are active (quiesce first)`);
  - `mail-state-migration.py selftest`, `dns-delta-plan.py --selftest` and
    `prod-mail-website-monitor.py --selftest` all pass;
  - `scripts/check-k3s-clusters.sh` passes (includes hermetic etcd and backup
    checks); `scripts/check-sops-encrypted.sh` and
    `scripts/check-sops-recipients.sh` pass; `scripts/check-prod-paths.sh
    --staged` passes;
  - validated DNS audit against the encrypted inventory and live authoritative
    zone produced 24 actions (`18` TTL + `6` replacements: `3` TLSA + `3` TXT)
    with exact rollback JSON; the encrypted TLSA pin validates against the
    s-gamma mail certificate SPKI.

## Cutover blocked on operator-owned DNS/registrar surface

`docs/registrar-panel-blocker.md` remains accurate: SOPS holds no registrar or
DNS-panel credential, the provider is authoritative/signing, and the remaining
cuts require authenticated panel actions. Specifically:

- the live provider still serves stale TLSA and DKIM TXT values and current
  TTLs; the validated plan requires 6 record replacements plus 18 TTL changes
  applied per record with pre/post checks and rollback;
- the production website's primary zone is not yet represented in the
  encrypted `dns_inventory` (the existing inventory covers the three hosted
  mail zones), and the s-delta/s-gamma edge certificate/route runtime lists do
  not yet include the primary website hostnames; adding them needs a new
  inventory/route/certificate change and ACME issuance before a per-record DNS
  cutover;
- delegation/DS/DNSSEC and missing MX provider actions named in
  `docs/registrar-panel-blocker.md` still need the operator or a narrowly
  scoped DNS API token in SOPS.

## Rollback / state retained

- s-gamma mail services (`postfix`, `dovecot`, `rspamd`), state, queue and
  website remain live and untouched; the prod mail writer is `0`.
- Prod mail PVC contains only the seed copy; final sync must refuse until
  s-gamma is quiesced and target remains scaled to zero.
- Rollback path: keep s-gamma serving; scale prod mail to `0`; restore source
  with `mail-state-migration.py restore-source` if ever quiesced; revert any
  applied DNS record from the saved rollback JSON; remove old s-gamma state
  only after operator stability approval.
- The k3s server secret restart-list fix was pushed to `main`; no protected
  `prod-network` paths were edited.

## Next operator steps

1. Provide the registrar/DNS panel action (or a narrow zone API token in SOPS),
   then apply the validated per-record plan (current 24 actions plus website
   zone/edge host records once added) with `check-dns-records.sh` and
   `check-dns-inventory-drift.sh` pre/post checks and the saved rollback set.
2. Add the primary website zone/hosts to the encrypted DNS inventory and edge
   runtime route/TLS lists, obtain the edge certificate, and re-run the
   s-delta staging checks.
3. Quiesce s-gamma mail, scale prod mail to `0`, run final-sync and require a
   manifest match, then scale prod mail to `1` and run SMTP/IMAP/DKIM/DANE and
   relay-unavailable negative tests.
4. Cut over the website per record, run `prod-mail-website-monitor.py --all
   --jsonl <sanitized-file>` continuously, and request operator approval before
   removing old s-gamma state.

## Latest probe (blocker record)

- Monitor fix pushed: `openssl s_client -quit` is unsupported by the Nix
  OpenSSL build; removing it makes `tls_ok` and `cert_days_ok` true for the
  live zone edges. Pre-cutover monitor still reports 8 failures: stale
  provider records (2 mismatches per zone), missing primary-zone inventory,
  and s-delta edge certificate SPKI not matching the s-gamma mail TLSA pin
  (DANE pin resolves to the legacy s-gamma mail certificate).
- Registrar/DNS credential probes returned:
  `NO_REGISTRAR_OR_DNS_API_SECRET_FILE` and
  `NO_CREDENTIAL_KEYS_IN_SDELTA_SOPS`; `docs/registrar-panel-blocker.md`
  begins `# BLOCKED: remaining registrar actions need a login this automation
  cannot hold`. The validated plan is 24 actions with rollback JSON (mode 0600)
  but cannot be applied without the operator's authenticated panel session or
  a narrowly scoped DNS API token in SOPS.
