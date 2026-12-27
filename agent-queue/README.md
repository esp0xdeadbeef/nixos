# Agent queue

The long-running `agent-queue` service on `s-agents` polls
`agent-queue/queue.json` on `main` from the operator-owned internal Git service
and runs one task at a time with `pi --print --approve`.

The service endpoint URL and its PSK/token are read only from runtime secret
files materialized from SOPS (`secrets/agent-git.yaml` ->
`/run/secrets/agent-git-endpoint`, `/run/secrets/agent-git-psk`,
`/run/secrets/agent-git-previous-psk`). They are never hardcoded in source,
docs, tests, git remotes, argv, logs, or audit records. There is deliberately
no public-GitHub fallback for the queue or repository path: if the internal
endpoint secret is missing/empty or the endpoint is unreachable, the worker
fails closed, writes `/persist/agent-queue/PAUSE`, records a sanitized reason
in `state.json`, and runs no tasks until the operator fixes the endpoint and
runs `agentctl resume`.

## Task format

```json
{
  "tasks": [
    {
      "id": "2026-12-27-task",
      "repo": "nixos",
      "priority": "P0",
      "task": "Do the thing in this repository.",
      "acceptance": "Run the relevant check and show the command/output."
    }
  ]
}
```

- `id` is unique and immutable; completed/failed ids are skipped by the local
  ledger at `/persist/agent-queue/state.json`.
- `repo` is a repository name under the configured owner.
- Optional: `branch` (default `main`), `push` (default `true`).
- The worker clones fresh under `/persist/agent-queue/jobs/` and pushes the
  result to the target branch.
- **P0 is async and push-first**: coherent changes are committed and pushed to
  the internal Git service immediately; validation runs afterwards and failures
  are fixed and pushed again. Work is never kept local while waiting for checks.
- Before every P0 task edits files or pushes, the worker briefly considers how
  the work could harm the operator or their privacy, secrets, data, machines,
  or services, and chooses the least harmful, reversible path. This is short
  reasoning only, not a gate, checklist, or full PvA.
- Do not edit the queue file from a worker task.

## Control

```sh
agentctl status
agentctl pause
agentctl resume
agentctl kill   # SIGTERM active task and pause the queue
```

`s-agents` is currently the single P0 worker; manager/HA split comes later.

## Internal Git PSK rotation

`secrets/agent-git.yaml` holds `endpoint`, `psk` (active), and `previous_psk`
(old grace generation). Its `.sops.yaml` rule is restricted to the `s-agents`
age recipients only. Rotate with old/new grace and SOPS updatekeys:

```sh
scripts/rekey agent-git status
scripts/rekey agent-git check
scripts/rekey agent-git rotate --dry-run
scripts/rekey agent-git rotate                # old psk -> previous_psk, new active psk
scripts/rekey agent-git rotate --rotate-data-key   # if the PSK was exposed
```

`rotate` re-encrypts the file and runs `sops updatekeys -y` automatically.

Hermetic worker test (mock HTTP on loopback + temporary bare repository,
including the unreachable-endpoint fail-closed path):

```sh
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py --selftest
scripts/rekey --selftest
```

One-shot endpoint check with a short timeout (reads only the configured runtime
secret files and prints no URL or credential):

```sh
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py --check-endpoint --timeout 5
```

## Watchers and audit

- `repo-watch.timer` clones/fetches every `esp0xdeadbeef` repo into
  `/persist/home/deadbeef/github`; state is in
  `/persist/agent-queue/repo-sync-state.json`.
- The Pi `secret-guard` extension blocks direct plaintext display of SOPS/age
  keys or decrypted secrets, warns/audits piped or redirected reads, writes
  `/persist/agent-queue/secret-audit.jsonl`, and emails the operator via
  `secret-alert-mail` on P0 tasks. See `docs/agent-watchers.md`.
