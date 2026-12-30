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

- Sender credentials are the active hosted mail-lane secrets encrypted to
  `s-agents` in SOPS:
  - `secrets/mail-account-005.yaml` key `mail/account/env` ->
    `/run/secrets/secret-alert-mail-account-env`
  - `secrets/mailbox-011.yaml` key `mailbox/env` ->
    `/run/secrets/secret-alert-mailbox-env`
- Operator recipient: resolved at runtime from the decrypted hosted mailbox env
  (`secrets/mailbox-011.yaml` -> `/run/secrets/mail-lane-mailbox-env`, catchall
  localpart plus domain). `SECRET_ALERT_TO` and `/run/secrets/operator-email`
  remain optional runtime overrides. No concrete address is stored in the repo.
- Infra alert recipient: `--include-infra` resolves the dedicated account
  localpart from `secrets/mail-account-006.yaml` ->
  `/run/secrets/mail-lane-infra-account-env` and the domain from
  `/run/secrets/mail-lane-mailbox-env`; no localpart or domain is hardcoded.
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
    declarative checks from `local.mail.lane.infraChecks` (failed systemd units,
    queue PAUSE marker, `agent-queue.service`, queue endpoint/auth check,
    cleanup-verifier and repo-watch audit states, and the hypervisor VM fleet
    checks). The VM checks SSH to `s-sigma`/`s-tau` and run
    `nixos-shell-vm-fleet-check`, which reports running guests whose systemd
    state is degraded or whose current image differs from the host generation's
    expected image. Any failure sends one alert
    to both the operator and the dedicated infra alert recipient via
    `secret-alert-mail --include-infra`, with a per-check cooldown.
- Profile/script: `profiles/nixos/mail/lane.nix` and
  `profiles/nixos/mail/mail-lane.py`, wired on `s-agents` in `default.nix` and
  `secret-alert.nix`. Runtime env files are materialized from decrypted SOPS:
  `/run/secrets/mail-lane-mailbox-env` (mailbox-011),
  `/run/secrets/mail-lane-issue-account-env` (mail-account-005) and
  `/run/secrets/mail-lane-infra-account-env` (mail-account-006).
- SOPS provisioning: `secrets/mailbox-011.yaml` includes `mail-account-005` and
  `mail-account-006` in `MAILBOX_ACCOUNTS`; the two new account files follow the
  hosted account env contract and are included in
  `profiles/mail/inventory.nix` `hostedMailAccounts`. Recipients were refreshed
  with `sops updatekeys -y`; the generic mailbox/account rules already include
  the `s-agents` age recipients. No operator-only value editing is required for
  roll-out; future credential or localpart changes are made operator-side with
  `sops edit` (never print or commit plaintext values).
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
jq . /persist/agent-queue/p-issues.json
jq . /persist/agent-queue/infra-check-state.json
```
