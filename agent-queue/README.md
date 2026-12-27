# Agent queue

This worker runs on the P0/break-glass box; see `docs/p0-breakglass.md` for
its declarative access, SOPS identity, recovery and naming.

The long-running `agent-queue` service on `s-agents` polls
`agent-queue/queue.json` on `main` from the operator-owned internal Git service
and runs one task at a time with `pi --mode rpc --approve`.

For each task the worker writes an immutable goal file under
`/persist/agent-queue/jobs/<task>/goal.md` plus a fresh snapshot of the
mandatory P0 operating docs at `/persist/agent-queue/jobs/<task>/p0-context.md`
(both outside the repo), sends `/goal @<goal-file> @<context-file>` as an RPC
`prompt` message, and consumes RPC events until the goal extension verifies the
spec hash plus a new solution commit and the run settles. The goal extension
inlines both files in full into the system prompt on every turn, so the
mandatory docs are always loaded without relying on the model choosing to read
them. The worker then enforces a mandatory push, verifies the remote branch
contains the solution commit and the working tree is clean, and only then marks
the task `done`; otherwise it leaves the task failed with the job artifacts.
The worker timeout aligns with the 24 h goal loop cap (default 25 h including
grace) and can be overridden per task with `timeout_seconds`.

## Mandatory P0 context

Every P0 goal run snapshots these files from the fresh job checkout before
launching `pi`, and fails closed (no `pi` launch, clear task failure) if any of
them is missing, unreadable or empty:

- `docs/p0-breakglass.md`
- `docs/agent-watchers.md`
- `agent-queue/README.md` (this file)

Keep this list in sync with `P0_MANDATORY_DOCS` in
`nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py` when a mandatory
P0 operating doc is added. `AGENTS.md` is already loaded by pi itself as the
`project_context` system-prompt section, so it is not duplicated in the
snapshot. The snapshot is rebuilt per run from the new job checkout; it is not
cached across tasks, and no private URLs or credentials may be placed in these
docs, the snapshot, tests or logs.

Tasks are consumed exactly once: a claimed trigger file under
`/persist/agent-queue/goals/` is atomically moved into the job directory, and the
consumed task entry is removed from `agent-queue/queue.json` (all other entries
preserved) and pushed before the goal starts. Cleanup is idempotent and leaves
no consumed trigger in the watch directory.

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

- `id` is unique and immutable; the task is removed from `queue.json` as soon
  as it is consumed, and results/artifacts are recorded under
  `/persist/agent-queue/jobs/` and the local ledger at
  `/persist/agent-queue/state.json`.
- Optional `timeout_seconds` overrides the worker timeout for one task.
- `repo` is a repository name under the configured owner.
- Optional: `branch` (default `main`), `push` (default `true`).
- The worker clones fresh under `/persist/agent-queue/jobs/` and pushes the
  result to the target branch.
- **P0 issues and fixes are pushed directly to `main`**: commit and push every
  coherent change to `main` immediately (async, push-first); never leave it
  local or on a side branch, and validate afterwards/fix forward. Work is never
  kept local while waiting for checks.
- Before every P0 task edits files or pushes, the worker briefly considers how
  the work could harm the operator or their privacy, secrets, data, machines,
  or services, and chooses the least harmful, reversible path. This is short
  reasoning only, not a gate, checklist, or full PvA.
- Never run `nixos-rebuild switch` or `nixos-rebuild boot` inside `s-agents` (or
  any nixos-shell VM). Update the box by activating the hypervisor host
  generation to admit the `s-agents` image candidate, then run
  `sudo vm-rollout s-agents` (preferred over a local-flake `vm-update`), from a
  current repo checkout on `s-sigma`, or `s-tau` as bare-metal fallback, after
  pausing/draining the queue and passing the boot/decryption/fallback gate.
  `vm-rollout`/`vm-update` call `authorize_start`, which clears the explicit
  stop marker; if the VM must end stopped, issue/queue `systemctl stop
  <vm>-vm.service` after the action is authorized (or during rollout to leave
  candidate pending), not before the manager command. s-agents may call
  `vm-rollout` itself only after the hypervisor's declarative s-agents SSH
  grant is deployed.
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
including the unreachable-endpoint fail-closed path, mandatory P0 doc context
snapshot content/refresh plus missing-doc fail-closed, goal-file/RPC dispatch,
verified push, missing-push, remote-mismatch, timeout, trivial-goal rejection,
and single-consumption/atomic cleanup):

```sh
python3 -m py_compile nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py --selftest
scripts/rekey --selftest
```

P0 verification audit (pushed commit + acceptance + goal-spec evidence for the
current and older P0 tasks; older tasks that predate goal files are reported as
honest gaps):

```sh
python3 scripts/audit-p0-tasks.py --task-id p0-rpc-goal-runner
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
- `p0-cleanup-verifier.timer` periodically reviews `agent-queue.py`, runs its
  hermetic self-test, and drives the real worker cleanup paths against
  temporary local repos for done/blocked/failed outcomes plus the live queue,
  state ledger, and watched goal directory. It writes pass/fail records to
  `/persist/agent-queue/p0-cleanup-verifier.jsonl`; failures send exactly one
  redacted operator alert via `secret-alert-mail`. The live queue file is
  read-only to the verifier. See `docs/agent-watchers.md`.
- The Pi `secret-guard` extension blocks direct plaintext display of SOPS/age
  keys or decrypted secrets, warns/audits piped or redirected reads, writes
  `/persist/agent-queue/secret-audit.jsonl`, and emails the operator via
  `secret-alert-mail` on P0 tasks. See `docs/agent-watchers.md`.
