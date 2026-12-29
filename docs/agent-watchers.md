# s-agents repo watcher and secret-access guard

Two good-faith P0 autonomy controls live on `s-agents` (see
`docs/p0-breakglass.md` for the box's role, declarative access,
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
- Checks: source review of the worker cleanup/queue/RPC contract, the worker's
  hermetic self-test, independent temporary-repo behavior probes for done,
  blocked, and failed queue/trigger tasks (single consumption, queue entry and
  watched trigger deletion, no terminal marking, no relaunch), and the live
  queue/state/watched-goal paths for stale consumed tasks.
- Audit: `/persist/agent-queue/p0-cleanup-verifier.jsonl` (JSONL; pass/fail
  records with sanitized evidence and alert delivery status).
- Failure alert: if the implementation is missing/broken, review/tests fail,
  or a stale consumed task remains active, writes the audit record and invokes
  `secret-alert-mail` once with a redacted operator alert. Pass writes a pass
  record and sends no email. The verifier never edits `agent-queue/queue.json`.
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

- Credentials are the existing testing-mailbox secrets already encrypted to
  `s-agents` in SOPS:
  - `secrets/mail-account-001.yaml` key `mail/account/env` ->
    `/run/secrets/secret-alert-mail-account-env`
  - `secrets/mailbox-001.yaml` key `mailbox/env` ->
    `/run/secrets/secret-alert-mailbox-env`
- Operator recipient: defaults to the repo's existing operator address; override
  with `SECRET_ALERT_TO` in the unit environment or an optional
  `/run/secrets/operator-email` SOPS key if added later.
- Helper logs `email_delivery` (`sent`/`failed`) records to the same audit JSONL.
- Optional SMTP overrides (for testing): `SECRET_ALERT_SMTP_URL`,
  `SECRET_ALERT_SMTP_HOST`, `SECRET_ALERT_SMTP_PORT`,
  `SECRET_ALERT_SMTP_SECURITY` (`ssl`/`starttls`/`plain`), `SECRET_ALERT_TO`.

Self-test:

```sh
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/secret-alert-mail.py --selftest
```

The mail self-test starts a local mock SMTP server and verifies env parsing,
message headers/body, and delivery.
