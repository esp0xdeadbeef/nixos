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

## Secret-access guard (Pi tool hook)

- Extension: `profiles/nixos/llm-clients/pi-extensions/secret-guard.ts`,
  installed into `~/.pi/agent/extensions/secret-guard.ts` where Pi is selected.
- Audit log: `/persist/agent-queue/secret-audit.jsonl` (JSONL; one record per
  detected read with tool, path/target, decision, task id/priority, cwd, session,
  alert outcome).
- Policy:
  - Reading a SOPS/age key (`.config/sops/age`, `id_ed25519`, etc.) or a
    decrypted secret path (`/run/secrets`, `/run/secrets.d`,
    `~/.config/sops-nix/secrets`, `/var/lib/sops-nix`) directly via the `read`
    tool or a direct shell display (`cat ...`, `sops -d ...`, `age -d ...`) is
    an **ERROR**: the tool call is blocked and audited.
  - Piped or stdout-redirected reads (`sops -d secrets/x.yaml | jq`,
    `cat /run/secrets/x > /tmp/out`) are **WARNING**: allowed, audited, and
    alerted on P0.
  - Copy/read commands that do not print plaintext (`cp`, etc.) are warnings.
  - Encrypted `secrets/*.yaml` inspection without decrypting is not flagged.
- P0 detection: `agent-queue.py` exports `AGENT_QUEUE_TASK_ID`,
  `AGENT_QUEUE_TASK_PRIORITY`, and `AGENT_QUEUE_TASK_REPO` to `pi`; the
  extension falls back to parsing the task prompt from the session branch.
  Non-P0 sessions still audit/block but skip email.
- Email alert: extension invokes `secret-alert-mail` for each P0 detection.
  Helper source: `nixos/virtual-machine/nixos-shell-vm/s-agents/secret-alert-mail.py`.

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

Self-tests:

```sh
node profiles/nixos/llm-clients/pi-extensions/secret-guard.ts --selftest
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/secret-alert-mail.py --selftest
```

The extension self-test covers positive/negative cases (direct secret read and
`sops -d` blocked as ERROR; piped/redirected reads allowed as WARNING; normal
files clean), the P0 audit JSONL record, and the alert-helper invocation. The
mail self-test starts a local mock SMTP server and verifies env parsing, message
headers/body, and delivery.
