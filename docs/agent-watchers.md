# s-agents repo watcher and secret-access guard

Two good-faith P0 autonomy controls live on `s-agents` (see
`docs/p0xx-breakglass.md` for the box's role, declarative access,
break-glass recovery and naming):

## Repository sync watcher

- Service/timer: `repo-watch.service` + `repo-watch.timer` (boot + every 15 min).
- Script: `nixos/virtual-machine/nixos-shell-vm/s-agents/repo-watch.py`
  (installed as `s-agents-repo-watch`).
- Owner: `esp0xdeadbeef`; every repository returned by GitHub is cloned into
  `/persist/home/deadbeef/github/<repo>` (the persisted `~/github` mount).
- Existing checkouts get `git fetch --prune --tags origin`. A clean checkout on
  its default branch is fast-forwarded only when it has no local commits ahead;
  dirty, diverged, non-default-branch, and non-git directories are preserved.
- State/audit path: `/persist/agent-queue/repo-sync-state.json` (per-repo action,
  note/error, timestamp).

Manual run/check:

```sh
systemctl start repo-watch.service
systemctl list-timers repo-watch.timer
jq . /persist/agent-queue/repo-sync-state.json
```

Hermetic self-test (fake gh + local bare remote; clone, fetch/ff, dirty
preservation, non-git safety):

```sh
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/repo-watch.py --selftest
```

## P0 queue-cleanup verifier

- Service/timer: `p0-cleanup-verifier.service` + `p0-cleanup-verifier.timer`
  (boot + every 6 h).
- Script: `nixos/virtual-machine/nixos-shell-vm/s-agents/cleanup-verifier.py`
  (installed as `s-agents-p0-cleanup-verifier`).
- Target checkout: `/persist/home/deadbeef/github/nixos` (updated by
  `repo-watch`).
- Checks: source review of the worker cleanup/queue/RPC contract (queue
  consumption ordered after post-check/validation), the worker's hermetic
  self-test, independent temporary-repo behavior probes for done, blocked, and
  failed queue/trigger tasks (single consumption, queue entry deletion only
  after a verified `GOAL DONE`, retention on blocked/unverified/test failure,
  watched trigger deletion, no terminal marking, no relaunch), and the live
  queue/state/watched-goal paths for stale consumed tasks. The hermetic
  self-test exercises the worker from the live repo checkout
  (`P0_CLEANUP_VERIFIER_REPO`) when present and only falls back to the
  store-pinned copy otherwise, so a repo advanced by repo-watch is not
  selftested through a stale deployed worker. Stale queue checks
  and remediation read the consumed branch (`origin/<branch>`) when the
  checkout is merely behind it: a preserved dirty mirror that lags the consumed
  branch is not a stale queue and is never pruned (remediation escalates
  instead). Failed test-gate entries left queued for retry are not treated as
  stale.
- Audit: `/persist/agent-queue/p0-cleanup-verifier.jsonl` (JSONL; pass/fail
  records with sanitized evidence and alert delivery status).
- Failure alert: if the implementation is missing/broken, review/tests fail,
  the verifier writes the audit record and invokes `secret-alert-mail` once
  with a redacted operator alert. Pass writes a pass record and sends no email.
- Stale-state remediation (bounded, idempotent): when a stale consumed task
  remains in `queue.json`, a queue entry is marked terminal instead of deleted,
  or a consumed trigger (state `done`/`completed`) remains in
  `/persist/agent-queue/goals/` (a crash leftover; failed retry and blocked
  operator-retained triggers are legitimate pending work and are never
  quarantined), the verifier runs, in order: (1) safe detection under the
  worker's own `/persist/agent-queue/.lock` (an exclusive non-blocking probe —
  an active worker fails the mutation closed, never touching running, valid
  pending, retry-cooldown or operator-owned/protected entries); (2) exactly one
  deduplicated redacted alert email stating the finding kind, sanitized task
  ids and planned remediation; (3) deterministic cleanup under that lock:
  prune only entries whose state ledger says terminal-consumed (`done`/
  `completed`), preserve every other entry verbatim, write `queue.json`
  atomically, and quarantine (never delete) stale triggers under
  `/persist/agent-queue/p0-cleanup-quarantine/`; (4) if reconciliation is unsafe
  or fails (lock held / prune failed), dispatch one bounded fixer via
  `s-agents-p0-cleanup-verifier-repair` with sanitized stale-state context,
  carrying per-finding dedup, a max-depth guard and a loop guard that refuses
  to act on fixer-created findings; (5) a deduplicated follow-up alert with the
  remediation result (`fixed`/`escalated`/`skipped`) and an audit record for
  every action in `/persist/agent-queue/p0-cleanup-verifier.jsonl`. Remediation
  run state lives in `/persist/agent-queue/p0-cleanup-verifier-remediation.json`
  so reruns are idempotent and the alerts are deduplicated. No secrets,
  addresses or private URLs enter alerts, fixer prompts or audit records.
- Self-repair: `p0-cleanup-verifier.service` has
  `OnFailure=p0-cleanup-verifier-repair.service`, which writes a P000 task
  trigger into `/persist/agent-queue/goals/` (`cleanup-verifier-repair.py`,
  independent of the verifier script) telling the agent-queue to fix the
  verifier/s-agents wiring and deploy s-agents from a rsynced checkout on
  `s-sigma` via `vm-update`/`vm-rollout`. It skips queueing while a repair
  trigger is already waiting or a repair task is still running. A runtime
  `/run/agent-queue/PAUSE` marker still blocks the worker from launching it;
  a reboot clears that marker.
- Repair helper self-test:
  `python3 nixos/virtual-machine/nixos-shell-vm/s-agents/cleanup-verifier-repair.py --selftest`
- Hermetic self-test (temporary local repos and mock SMTP only):

```sh
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/cleanup-verifier.py --selftest
```

Manual one-shot run (matches the timer service):

```sh
systemctl start p0-cleanup-verifier.service
systemctl list-timers p0-cleanup-verifier.timer
jq . /persist/agent-queue/p0-cleanup-verifier.jsonl
```

## Secret-access guard (removed)

The Pi `secret-guard` extension was removed; Pi no longer filters or blocks
secret reads. `secret-alert-mail` remains available for other watchers.

### Mail/SOPS contract

- Sender credentials are each host's own hosted mailbox account encrypted in
  SOPS (for `s-agents`: `secrets/mail-account-s-agents.yaml` key
  `mail/account/env` -> `/run/secrets/secret-alert-mail-account-env`), with the
  shared hosted mailbox env from `secrets/mailbox-011.yaml` key `mailbox/env` ->
  `/run/secrets/secret-alert-mailbox-env`. The inbound issue mailbox account
  (`secrets/mail-account-005.yaml`) is used only for `mail-lane-issue-sync`.
- Operator recipient: resolved at runtime from the decrypted hosted mailbox env
  (`secrets/mailbox-011.yaml` -> `/run/secrets/mail-lane-mailbox-env`, catchall
  localpart plus domain). `SECRET_ALERT_TO` and `/run/secrets/operator-email`
  remain optional runtime overrides. No concrete address is stored in the repo.
- Infra alert recipient: `--include-infra` resolves the dedicated account
  localpart from `secrets/mail-account-006.yaml` ->
  `/run/secrets/mail-lane-infra-account-env` and the domain from
  `/run/secrets/mail-lane-mailbox-env`; no localpart or domain is hardcoded.
- Issue mailbox status recipient: `--issue-mailbox-only` resolves the localpart from
  the mailbox env key `MAILBOX_STATUS_REPORT_LOCALPART` and the domain from
  `MAILBOX_DOMAIN`; the host's sender address is its own account localpart plus
  that domain. No concrete mailbox address is stored in the repo.
- Helper logs `email_delivery` (`sent`/`failed`) records to the audit JSONL with
  recipient roles only; addresses and credentials never enter audit records.
- Optional SMTP overrides (for testing): `SECRET_ALERT_SMTP_URL`,
  `SECRET_ALERT_SMTP_HOST`, `SECRET_ALERT_SMTP_PORT`,
  `SECRET_ALERT_SMTP_SECURITY` (`ssl`/`starttls`/`plain`), `SECRET_ALERT_TO`.
- Self-rotation notification recipient/domain: `secrets/rotation-notify.yaml`
  keys `rotation/notify/email` and `rotation/notify/portal-domain`, wired in
  `secret-alert.nix` as `/run/secrets/rotation-notify-email` and
  `/run/secrets/rotation-notify-portal-domain`. `scripts/rekey email rotate`
  resolves them at runtime after successfully rotating the mail account SOPS
  files and sends one notification with current WiFi SSIDs/PSKs and the portal
  enrollment link; nothing from the notification body is logged or audited.

Self-test:

```sh
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/secret-alert-mail.py --selftest
```

The mail self-test starts a local mock SMTP server and verifies env parsing,
message headers/body, and delivery.

## Operator issue-mail and infra health lane

- Service/timers:
  - `mail-lane-issue-sync.service` + `.timer` (boot + every 5 min): reads the
    dedicated inbound issue mailbox over IMAP (`BODY.PEEK[]`), parses and
    classifies messages into the canonical `P000`-`P999` bands (`P000`-`P099` prod/urgent, `P100`-`P199` preprod urgent, `P200`-`P999` testing/wishlist), and records sanitized entries in
    `/persist/agent-queue/p-issues.json`. Safe deduplication uses Message-ID /
    content hashes; automated replies are ignored; message bodies, sender
    addresses, credentials and private URLs are never stored or logged.
  - `mail-lane-aging.service` + `.timer` (boot + every 30 min): alerts the
    operator through `secret-alert-mail` when a queued/unaccepted P-issue has
    had no progress for more than 24 h. A per-issue cooldown (24 h default)
    prevents alert spam; accepted/progressed issues are never alerted.
  - `mail-lane-infra.service` + `.timer` (boot + every 2 min): runs the
    declarative checks from `local.mail.lane.infraChecks` (on `s-agents` empty
    because status updates moved to the per-machine report below). Any failure
    sends one alert to both the operator and the dedicated infra alert recipient
    via `secret-alert-mail --include-infra`, with a per-check cooldown.
  - Per-machine status report: `local.mail.statusReport` in
    `profiles/nixos/mail/status-report.nix` installs
    `mail-status-report.service` + `.timer` on each machine. The machine runs
    its own declarative checks locally (including `nixos-shell-vm-fleet-check`
    on the hypervisors, which reports running guests whose systemd state is
    degraded or whose current image differs from the host generation's expected
    image) and mails a status update from its own mailbox account to the
    SOPS-resolved issue inbox via `secret-alert-mail --issue-mailbox-only`, with a
    per-check cooldown. Wired on `s-sigma`, `s-tau` and `s-agents`.
- Admin-app status digest monitor: `local.mail.statusDigest` in
  `profiles/nixos/mail/status-digest.nix`, wired on the host that runs the
  production admin-app (`s-k3s-sigma-prod`). Its `mail-status-digest.service` +
  `.timer` reads `/data/status-snapshot.json` through a read-only
  `k3s kubectl ... exec -c admin-app -- cat` command (the real
  `write_status_snapshot` contract from `autonomous-pentesting-service`),
  classifies expected onboarding/authorization suspension as BLOCKED (never a
  fault alarm) while keeping real dependency/overlay/release/guest/replication
  faults FAILED, renders blocked permissives with owner/next-action and
  apps as stale/PENDING/N/A instead of UNKNOWN, detects missing snapshots and
  stale writer/probe/heartbeat/replication state using configured thresholds
  and aging timestamps, runs bounded configured recovery
  (control-plane/admin-app, probe/reconcile, health-job/guest-agent/heartbeat),
  re-reads and re-derives state, and escalates with owner/action when recovery
  fails or any stale reason remains; the immediate stale alarm never suppresses
  the daily digest. A persistent stale condition still emits the scoped digest
  tagged `[STALE][STATUS][...]` (stale data is never presented as fresh), and
  when delivery is genuinely impossible the digest is persisted under
  `status-digest-deferred/` in the state directory plus a deferred alert, so it
  is never silently dropped. `status_digest` does not return a hard failure that
  skips digest generation: it returns nonzero only when delivery genuinely
  failed. Stale-alert dedup keys clear after
  recovery/freshness so recurrence alarms again while bounded cooldown dedup
  holds during an ongoing incident. Daily digests are scoped per
  recipient/project/context: operator gets all contexts, external recipients
  only their own project/context ids from the runtime recipient allowlist file,
  empty digests are omitted, the environment label comes from the snapshot's
  real deployment config, and recipient addresses come only from runtime
  SOPS/allowlist files (never snapshot plaintext email fields). No secrets,
  credentials, addresses, private URLs or payloads enter mail, audit, logs or
  state.
- Profile/script: `profiles/nixos/mail/lane.nix` and
  `profiles/nixos/mail/mail-lane.py`, wired on `s-agents` in `default.nix` and
  `secret-alert.nix`. Runtime env files are materialized from decrypted SOPS:
  `/run/secrets/mail-lane-mailbox-env` (mailbox-011),
  `/run/secrets/mail-lane-issue-account-env` (mail-account-005) and
  `/run/secrets/mail-lane-infra-account-env` (mail-account-006).
- SOPS provisioning: `secrets/mailbox-011.yaml` includes `mail-account-005`,
  `mail-account-006`, `mail-account-s-agents`, `mail-account-s-sigma` and
  `mail-account-s-tau` in `MAILBOX_ACCOUNTS` plus the issue mailbox localpart
  metadata key; the per-machine account files follow the hosted account env
  contract and are included in `profiles/mail/inventory.nix`
  `hostedMailAccounts`. `.sops.yaml` grants each host only its own account file
  (and the mailbox metadata it needs), while `s-gamma`/`s-mail-classifier` and
  operator keys retain mail-server access. Future credential or localpart
  changes are made operator-side with `sops edit` (never print or commit
  plaintext values).
- Hermetic self-test (mock IMAP + mock SMTP, no real domain or address):

```sh
python3 profiles/nixos/mail/mail-lane.py --selftest
python3 nixos/server/vm-fleet-check.py --selftest
```

- Manual one-shot runs (match the timer services):

```sh
systemctl start mail-lane-issue-sync.service
systemctl start mail-lane-aging.service
systemctl start mail-lane-infra.service
systemctl start mail-status-report.service
jq . /persist/agent-queue/p-issues.json
jq . /persist/agent-queue/infra-check-state.json
```

