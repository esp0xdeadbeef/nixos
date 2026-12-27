# Agent queue

The long-running `agent-queue` service on `s-agents` polls
`agent-queue/queue.json` on `main` and runs one task at a time with
`pi --print --approve`.

## Task format

```json
{
  "tasks": [
    {
      "id": "2026-12-27-example",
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
- `repo` is a repository name under the `esp0xdeadbeef` owner.
- Optional: `branch` (default `main`), `push` (default `true`).
- The worker clones fresh under `/persist/agent-queue/jobs/` and pushes the
  result to the target branch.
- **P0 is async and push-first**: coherent changes are committed and pushed to
  GitHub immediately; validation runs afterwards and failures are fixed and
  pushed again. Work is never kept local while waiting for checks.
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

## Watchers and audit

- `repo-watch.timer` clones/fetches every `esp0xdeadbeef` repo into
  `/persist/home/deadbeef/github`; state is in
  `/persist/agent-queue/repo-sync-state.json`.
- The Pi `secret-guard` extension blocks direct plaintext display of SOPS/age
  keys or decrypted secrets, warns/audits piped or redirected reads, writes
  `/persist/agent-queue/secret-audit.jsonl`, and emails the operator via
  `secret-alert-mail` on P0 tasks. See `docs/agent-watchers.md`.
