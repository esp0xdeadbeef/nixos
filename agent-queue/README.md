# Agent queue

This worker runs on the P000-P099/break-glass box; see `docs/p0xx-breakglass.md`
for its declarative access, SOPS identity, recovery and naming.

The long-running `agent-queue` service on `s-agents` is a concurrent queue
grabber: it polls the operator-owned internal Git queues, pops ready items into
parallel task workers, and segments each item onto a shared segment work queue
grabbed by executor agents. It never uses `deepseek-v4-pro`; all phases use
`deepseek-flash` with an adaptive thinking ladder
(`AGENT_QUEUE_THINKING_LADDER`, default `off,off,off,low,low,high,max`):

1. **Start at off/none**: every task attempt, translator/segmenter, segment
   executor, post-check and pre-prod validator begins with thinking `off`.
   The whole attempt is retried at the same/lower tier before escalating, so
   the cheap `off` agents get several tries first; after a deterministic
   post-change check failure that survives same-level repair, duplicate
   same-level attempts are skipped and the ladder escalates.
2. **Translate/segment**: one non-interactive `pi --print` call turns the
   immutable task goal + mandatory P0 context into 1..12 concrete JSON
   segments (ids, instructions, acceptance, `depends_on`, optional per-segment
   `thinking`). The planner may assign subagents `off`/`low`/`high`/`max`, but
   the worker clamps each segment to the planner's current level; max is only
   reached after repeated failures and can re-segment the complex item over
   `low`/`off` subagents.
   Whether subagent segments are allowed is an explicit required boolean per
   task, `subagents`: `false` always forces one single segment (ignoring any
   multi-segment planner output, which is kept in `segments-planned.json`),
   while `true` is best-effort: the planner may split into parallel segments
   where genuinely useful on the first attempt too, but keeping a clear task as
   one segment remains valid. The commit hook
   `scripts/check-agent-queue-json.py` rejects queue tasks that omit or
   mistype `subagents`.
3. **Segment execution**: each segment runs in its own git worktree via
   `pi --mode rpc --approve` with `/goal @<segment-goal> @<p0-context>` at its
   chosen/clamped thinking level; multiple segments and tasks run concurrently.
   Each segment commits locally and never pushes.
4. **Python parse self-check (explicit escape hatch)**: changed `.py` files
   are compiled/parsed. On a parse error the worker opens a clearly logged,
   audited escape hatch (`ESCAPE HATCH:` in `worker.log`, plus
   `parse-selfcheck.json` in the job directory): it spawns a `deepseek-flash`
   high-thinking self-check agent that may edit only the broken files, commits
   with `fix(parse-selfcheck): ...`, and the worker re-parses before
   continuing. `.githooks/pre-commit` rejects syntax-broken staged Python, so
   relying on this hatch as a shortcut is not allowed.
5. **Deterministic post-change checks**: before any LLM post-check, the worker
   runs hard checks over the changed files: `nixpkgs-fmt --check` and
   `nix-instantiate --parse` for changed `.nix`, `shellcheck --severity=error`
   for changed `.sh`, and for changed host/config tasks it resolves affected
   hosts/units (path, task/acceptance hostnames, error unit names, or explicit
   `verify_hosts`/`verify_units`) and realises only those systemd service
   script derivations (`nix eval` context -> `nix-store --realise`, never a full
   host closure or `nixos-rebuild`). On failure it writes `checks.json` and
   spawns a same-thinking-level repair agent restricted to the changed files,
   committing `fix(deterministic-check): ...` and re-running the checks before
   continuing.
6. **Acceptance checks + post-check + pre-prod validation**: before any
   push, from the repo worktree, the worker runs the task's optional
   `acceptance_commands` (a list of non-empty strings, each executed verbatim
   with `/bin/sh -c` in the repo worktree) and `bash run-all-tests.sh` when
   that file is present (repo root or the directory of any changed file). Any
   nonzero result fails closed: no push, no validation, queue entry retained
   (same-level deterministic repair is attempted first, bounded by the
   ladder). Then the post-check reviews the integrated diff and deterministic
   check results against the parent task/acceptance at the current ladder
   level. The read-only pre-prod validation agent then runs before **every**
   push for every priority band, regardless of `postcheck.needs_validation`
   (including P100 with `needs_validation=false`); its prompt instructs it to
   actually execute the acceptance commands, `bash run-all-tests.sh` when
   present, and relevant nix/test checks, to inspect produced outputs and the
   diff, and to reject docs-only or unapplied-patch results when code/tests
   are required. `ok=true` requires non-empty evidence and explicit commands
   with the observed result; executed check evidence is stored in
   `checks.json` (`acceptance`) and `acceptance-checks.json`.
7. **Single verified push**: queue consumption and branch pushes are serialized
   by global gates; before pushing, the task branch is rebased onto the latest
   remote branch. The worker verifies the remote contains the solution commit
   and the working tree is clean, and only then marks the task `done`.

For each task the worker still writes `/persist/agent-queue/jobs/<task>/goal.md`
and a fresh mandatory-doc snapshot at
`/persist/agent-queue/jobs/<task>/p0-context.md` (outside the repo), plus
`segments.json`, `checks.json`, `postcheck.json`, `validation.json` and
per-segment `segments/<id>/` artifacts (plus `deterministic-check.json` when a
same-level repair was needed). The mandatory docs are inlined in full for every
segment goal so no agent relies on choosing to read them. The worker timeout
aligns with the 24 h goal loop cap (default 25 h including grace) and can be
overridden per task with `timeout_seconds`. Segments inherit the task timeout
by default (an explicit lower cap can be set with
`AGENT_QUEUE_SEGMENT_TIMEOUT_SECONDS`), while one-shot translator/post-check/
validation phases keep their bounded default
(`AGENT_QUEUE_ONE_SHOT_TIMEOUT_SECONDS`, default 1800 s).

## Priority bands (P000-P999)

Priorities are exactly three-digit `PXXX` values in `P000`-`P999`. A task's band
is the whole meaning; no separate short priority names exist.

| Band | Meaning | Routing / push policy |
| --- | --- | --- |
| `P000`-`P099` | prod/urgent/direct fix; privileged P000-P099 queue-grabber, push-first | May push directly to `main`; default branch `main`. |
| `P100`-`P199` | pre-prod urgent but no fire | Preprod/task branch + PR only; default `preprod/<task-id>`; never `main` or `testing`. On creation/activation notify the P000-P099 queue/operator. |
| `P200`-`P999` | testing/wishlist; must be implemented someday, nice-to-have | Testing branch `testing` and `agent-queue/testing-queue.json` only, plus low-priority VM `s-testing-lowprio`; never `main`. On creation/update notify the related P100-P199 task/operator. |

Execution order is strict numeric `PXXX` ascending
(`P000`<`P001`<`P004`<`P009`<`P100`<`P199`<`P200`<`P999`), independent of
queue-file order; equal priorities tie-break deterministically by original
queue position (stable FIFO), subject to existing safety/locks. Missing, empty
or malformed priorities (including non-padded short forms) are rejected
fail-closed before `pi` launches and sort last without being dropped.

## Mandatory P0 context

Every goal run snapshots these files from the fresh job checkout before
launching `pi`. If a non-main task branch predates a doc that exists on `main`
(so the doc is missing only on that branch), or the task targets another
repository and the docs live in the `nixos` queue checkout, the worker
snapshots the missing docs from the queue checkout/`main` instead of failing
the task. It still fails closed (no `pi` launch, clear task failure) if any
doc is missing on the checkout, the queue checkout and `main`, unreadable, or
empty:

- `docs/p0xx-breakglass.md`
- `docs/agent-watchers.md`
- `agent-queue/README.md` (this file)

Keep this list in sync with `P0_MANDATORY_DOCS` in
`nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py` when a mandatory
operating doc is added. `AGENTS.md` is already loaded by pi itself as the
`project_context` system-prompt section, so it is not duplicated in the
snapshot. The snapshot is rebuilt per run from the new job checkout; it is not
cached across tasks, and no private URLs or credentials may be placed in these
docs, the snapshot, tests or logs.

A claimed trigger file under `/persist/agent-queue/goals/` is atomically
moved into the job directory and cleaned up idempotently, leaving no consumed
trigger in the watch directory.

Queue tasks are **not** removed from their queue file before the goal starts.
The worker verifies the entry is still present before launching, keeps it in
the queue while the goal runs, and consumes it (removing only that entry, all
other entries preserved and pushed to the queue's own branch: `main` for
`agent-queue/queue.json`, `testing` for `agent-queue/testing-queue.json`) only
after the deterministic checks, post-check, pre-prod validation and verified
task push have succeeded and the goal reached `GOAL DONE`. A consumed task
cannot be relaunched. Failed, rejected, timed-out or test-rejected tasks remain
in the queue with `status: failed` in `state.json` and are retried after a
cooldown (`AGENT_QUEUE_FAILED_RETRY_SECONDS`, default 300s) while their current
priority/push policy is valid; permanently invalid policy tasks remain visible
for operator re-routing. A task that ends `GOAL BLOCKED` is recorded as
`status: blocked` and stays queued for an operator retry instead of being
consumed or auto-launched in a loop; a new trigger file for the same task id
is an explicit operator retry and is accepted for failed or blocked ids. `scripts/check-agent-queue-json.py` also
enforces queue lanes: `P000`-`P199` only in `agent-queue/queue.json` and
`P200`-`P999` only in `agent-queue/testing-queue.json`.

The internal service endpoint URL and its PSK/token are read only from runtime
secret files materialized from SOPS (`secrets/agent-git.yaml` ->
`/run/secrets/agent-git-endpoint`, `/run/secrets/agent-git-psk`,
`/run/secrets/agent-git-previous-psk`). They are never hardcoded in source,
docs, tests, git remotes, argv, logs, or audit records. While `endpoint` is
unset or empty, the worker falls back to GitHub using `/run/secrets/gh-token`
so pending tasks are still picked up. Endpoint/network errors are logged,
recorded as a sanitized reason in `state.json`, and retried on the next poll;
they never create `/run/agent-queue/PAUSE`. Only an explicit operator
`agentctl pause` pauses the queue, and `agentctl resume` clears it; the marker
is on runtime tmpfs so a reboot lifts the pause automatically.

## Task format

```json
{
  "tasks": [
    {
      "id": "2026-12-27-task",
      "repo": "nixos",
      "priority": "P000",
      "subagents": false,
      "branch": "main",
      "requester": "operator",
      "origin": "mail-lane",
      "linked_issue": "issue-123",
      "promoted_from": "p1-original-task",
      "notify": ["operator", "p000-queue"],
      "task": "Do the thing in this repository.",
      "acceptance": "Run the relevant check and show the command/output."
    }
  ]
}
```

- `id` is unique and immutable; the task stays in its queue until its test
  gates and verified push complete, then the entry is consumed and results/artifacts are recorded
  under `/persist/agent-queue/jobs/` and the local ledger at
  `/persist/agent-queue/state.json`. Failed entries remain queued and are
  retried after the retry cooldown while their current priority/push policy is
  valid, so stale failure state from old malformed priorities does not skip a
  fixed queued item; tasks whose current policy is still invalid stay queued
  and are skipped until the operator re-routes them. Blocked entries remain
  queued with `status: blocked` and wait for an operator retry (clear their
  ledger entry or re-route the task) rather than being consumed or looping.
- `subagents` is required and must be boolean: `false` forces a single segment,
  `true` lets the planner best-effort split into parallel subagent segments
  (one segment is still valid).
- Optional `timeout_seconds` overrides the worker timeout for one task.
- `repo` is a repository name under the configured owner, or a wildcard
  pattern such as `network-*` (`prefix*suffix`; bare `*` and invalid globs are
  rejected fail-closed by the worker and `scripts/check-agent-queue-json.py`).
  Wildcard expansion: the worker lists the owner's repos from GitHub with the
  existing gh token (`/run/secrets/gh-token`), excludes private repos BEFORE
  indexing (they are never cloned, committed, or listed as candidates) and
  unrelated repos, writes metadata plus local mirror `README.md`/`AGENTS.md`
  and top-level file names into `repo-index.json`, runs a read-only LLM
  `repo-index` phase that selects only relevant public candidates into
  `repo-selection.json` (fails closed on empty, unknown, duplicate, or
  private selections), then executes each selected repo in its own isolated
  worktree/branch and pushes that repo's own branch. The queue entry is
  consumed once only after ALL selected repos pass validation and push; on
  any failure the entry stays queued and the failing repo is reported in
  `worker.log` and `state.json` (`repo_results`/`error`). `state.json` records
  `selected_repos` and per-repo commits in `repo_commits`.
- Optional `acceptance_commands`: list of non-empty strings executed verbatim
  in each repo worktree before post-check/validation; nonzero fails closed.
- `priority` is canonical `PXXX` in `P000`-`P999`; see the table above.
  Short or malformed priority values are rejected fail-closed.
- Optional `branch`: `P000`-`P099` defaults to `main`; `P100`-`P199` defaults to
  `preprod/<id>` and may only target a non-main, non-testing preprod/task
  branch for PR review; `P200`-`P999` must target `testing`.
- Optional metadata for cross-band notifications: `requester`, `origin`,
  `linked_issue`, `promoted_from` and notify targets (`notify` or
  `notify_targets`, string or list). Values are sanitized before logging or
  notifying; task/acceptance text is never copied into notifications.
- Optional `push` (default `true`).
- Optional `verify_hosts` / `verify_units` (string or list) declare extra
  NixOS hosts/service units to include in the deterministic targeted build
  checks; hostnames and failing unit names mentioned in `task`/`acceptance`
  are also detected, but explicit fields avoid ambiguity for shared modules.
- The worker clones fresh under `/persist/agent-queue/jobs/` and pushes the
  result to the target branch. Missing task branches are created locally from
  `main` (`testing` for `P200`-`P999`, `preprod/<id>` or the explicit
  preprod/task branch for `P100`-`P199`).

### Queue examples for each band

```json
{"id": "p099-hotfix", "repo": "nixos", "priority": "P099", "subagents": false, "task": "Urgent prod fix.", "acceptance": "Show the fix and check output."}
{"id": "p100-preprod", "repo": "nixos", "priority": "P100", "subagents": false, "requester": "operator", "origin": "mail-lane", "linked_issue": "issue-100", "notify": ["p000-queue"], "task": "Urgent pre-prod fix.", "acceptance": "Show the PR and check output."}
{"id": "p199-preprod-branch", "repo": "nixos", "priority": "P199", "subagents": false, "branch": "agent/p199-pr", "task": "Upper pre-prod band fix.", "acceptance": "Show the PR and check output."}
{"id": "p200-testing", "repo": "nixos", "priority": "P200", "subagents": false, "branch": "testing", "linked_issue": "issue-200", "notify": ["p100-task"], "task": "Nice-to-have testing feature.", "acceptance": "Show the testing branch result."}
{"id": "p999-wishlist", "repo": "nixos", "priority": "P999", "subagents": false, "branch": "testing", "task": "Future wishlist item.", "acceptance": "Show it on the testing branch."}
```

Boundary meanings:

- `P099` is the top of `P000`-`P099` (prod/urgent/direct fix): default
  `branch: "main"`, direct main push allowed.
- `P100` is the bottom of `P100`-`P199` (pre-prod urgent, no fire): default
  `branch: "preprod/<id>"`, PR only; creation emits `p1_created_notify_p0`.
- `P199` is the top of `P100`-`P199`: same preprod/task-branch rule (an
  explicit non-main, non-testing branch is allowed, e.g. `agent/p199-pr`).
- `P200` is the bottom of `P200`-`P999` (testing/wishlist): only the `testing`
  branch/testing queue, low-priority VM; creation/update emits
  `p2_feature_request_notify_p1`.
- `P999` is the top of `P200`-`P999`: same testing/wishlist rule.

### Band execution and push rules

- **`P000`-`P099` (prod/urgent/direct fix)** may push directly to `main`:
  commit and push every coherent change to `main` immediately (push-first)
  through the worker's single serialized push gate, after the max post-check
  and pre-prod validation phases pass; never leave work local or on a side
  branch.
- **`P100`-`P199` (pre-prod urgent, no fire)** never push to `main` or
  `testing`: they push only to their explicit preprod/task branch and go
  through a pull request/review before merge. Creation/activation emits
  `p1_created_notify_p0` so the P000-P099 queue/operator knows it exists.
- **`P200`-`P999` (testing/wishlist)** live in
  `agent-queue/testing-queue.json` on the `testing` branch and push only to
  `testing`; `main` is never touched. Consuming a task removes it from the
  testing queue on `testing`. Creation or content update emits
  `p2_feature_request_notify_p1` so the related P100-P199 task/operator knows
  a testing feature request exists.
- **Duplicate check**: every generated goal tells agents to check the testing
  push street `testing` (including `agent-queue/testing-queue.json`) and the
  dedicated low-priority testing VM `s-testing-lowprio` for an existing fix or
  in-progress change before duplicating work.
- **P100-P199 included in a P000-P099/main merge**: when a `P000`-`P099` main
  push includes a `P100`-`P199` request (via `promoted_from`, `linked_issue`,
  `notify` metadata, or a merged ancestor commit), the worker emits
  `p1_included_in_p0_merge_notify_requester` to notify the operator/requester
  who made the original future request.
- Before every task edits files or pushes, the worker briefly considers how the
  work could harm the operator or their privacy, secrets, data, machines, or
  services, and chooses the least harmful, reversible path. This is short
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

### Cross-band notification/status events

Events use the existing audit/mail/status foundation and are logged outside the
agent context at `/persist/agent-queue/band-events.jsonl` (override with
`AGENT_QUEUE_EVENT_LOG`) with delivery through `secret-alert-mail` (override
with `AGENT_QUEUE_NOTIFY_CMD`). State dedup keys live in
`/persist/agent-queue/state.json` (`notifications`). Event records contain only
task/repo/priority/band/safe metadata and sanitized values; URLs, email
addresses, token-like values, secrets and task/acceptance payloads never enter
events, logs or mail. A notification failure is recorded as `delivery.status:
failed` and never rolls back a task or its verified push.

## Main-branch protection and priority classes

This protection contract is documented as a P000-P099 change
(`p0-document-main-protection`); push-first remains intact.

Exact rule:

- Direct push to `main` is allowed only for a `P000`-`P099` priority from the
  trusted `s-agents` break-glass worker/operator path. `P000`-`P099` fixes
  still commit and push to `main` immediately (push-first), validate afterwards
  and fix forward.
- Any `P100`-`P999` priority must not push directly to `main`. `P100`-`P199`
  work is routed to a separate preprod/task branch and merged through a reviewed
  PR path; `P200`-`P999` work goes to the testing push street (`testing` branch,
  queue `agent-queue/testing-queue.json`). The queue worker enforces this
  fail-closed: missing, empty or malformed priority is rejected; a non-P000-P099
  task whose target is `main` (or `refs/heads/main`) is rejected before pi is
  launched and before any queue or goal push (its queue entry stays for operator
  re-routing); `P100`-`P199` with no branch defaults to `preprod/<id>` and is
  cloned from that branch; `P200`-`P999` with no branch defaults to `testing`
  and rejects any other branch. `push_branch` enforces the same band rule.
- Server-side protection and worker validation are both required: Git/Forgejo
  and GitHub branch protection restrict which identity has main-push authority,
  while the priority band is known only to the queue worker and cannot be
  inferred from a commit.

Priority/worker classes:

- Privileged `P000`-`P199` tasks are executed only by the `s-agents`
  break-glass worker; among them only `P000`-`P099` has the trusted-worker
  direct-main exception. `P100`-`P199` uses a preprod/task branch and PR;
  `P200`-`P999` uses the testing branch/testing queue. Other VMs/agents receive
  only scoped per-repo/per-environment tokens, read-only mirrors, or separate
  testing/preprod deploy credentials. They never receive `s-agents`
  break-glass access, the main-push identity, or main-push authority.

Migration/configuration notes:

- *Internal Git / Forgejo (canonical)*: add a protected-branch rule for `main`
  (Forgejo branch protection/ruleset): enable protection, disallow
  force-push/deletion, require pull request/review/status checks where
  configured, and whitelist only the dedicated `s-agents` trusted-worker/
  main-push identity for direct pushes (no shared admin or deploy tokens).
  Keep an explicit operator emergency-admin recovery path. Configure through the
  forge UI/API with admin credentials materialized from SOPS at runtime, never
  committed to the repo or logs. Stage by verifying `P000`-`P099` still pushes
  directly to `main`, `P100`-`P999` targeting `main` is rejected and routed to
  its task/preprod/testing branch, and a reviewed PR merges; then enable
  enforcement.
- *GitHub*: apply the equivalent branch protection/ruleset for `main`:
  restrict direct pushes to the trusted maintainer/break-glass identity (or
  disallow direct pushes entirely if GitHub is only a one-way mirror), require
  PRs/reviews/status checks, block force-push/deletion, and remove write/deploy
  keys from other VMs. Keep GitHub Actions/secrets/webhooks disabled on mirrors
  per the one-way mirror plan; the canonical protection and merge decision live
  on the internal forge. Run the same verification before enforcement.
- Rollback/recovery: retain the previous protection configuration and operator
  emergency path. If a service cannot express actor-restricted direct push,
  deny direct pushes for all normal users/tokens and allow only reviewed PRs
  (or the dedicated `s-agents` identity). Never place private URLs or
  credentials in docs, tests, logs or audit records.

## Non-prod/testing lane and dedicated low-priority VM

Non-prod/test-only nixos-shell workloads (preprod/testing clusters, legacy lab
helpers, `s-test`, etc.) are off the boot path on prod hypervisors through the
single `profiles/nixos/testing-lane.nix` (`local.testingLane`) policy. On
`s-sigma`/`s-tau` only prod/required VMs start on boot; `s-router-neon-new` and
`s-router-cobalt-new` are the only always-on test/SAT exemptions. Start test
VMs on demand with `testing-lane start <vm>` / `testing-lane stop <vm>` (wraps
the existing `nixos-shell-vm-manager` `<vm>-vm.service` units).

`s-sigma` also carries one dedicated low-priority VM, `s-testing-lowprio`
(`local.testingLane.enable = true`), for `P200`-`P999` wishlist/testing work and
non-blocking tests. It never auto-starts, has low CPU/IO/memory priority, uses
user-mode networking and carries no prod secrets; it is separate from `s-agents`
(the privileged `P000`-`P199` queue-grabber) and all prod VM units. See
`docs/nonprod-testing-lane.md`, including the defined
`nixos-shell-vm-manager` priority/lazy-build follow-up.

## Queue-grabber concurrency and context lanes

The worker runs `AGENT_QUEUE_TASK_WORKERS` task workers (default 4) and
`AGENT_QUEUE_SEGMENT_WORKERS` segment executors (default 24) in one process.
Queue consumption and final pushes share one global gate so they can never race
on a queue branch; segment worktrees are isolated; post-check/validation run
before the single push.

`agent-queue/context-lanes.py` also provides the standalone per-context lane
lock layer: per-context lane locks let different contexts execute in parallel
while `global-consume`/`global-push` gates keep shared queue consumption and
branch pushes serialized; a bounded scheduler enforces concurrency limits.
Prove the contract hermetically with:

```sh
python3 agent-queue/context-lanes.py --selftest
```

The installed helper on the box is `agent-queue-context-lanes`.

## Control

```sh
agentctl status
agentctl pause
agentctl resume
agentctl kill   # SIGTERM worker (interrupts active tasks) and pause the queue
```

The pause marker is runtime-only at `/run/agent-queue/PAUSE`, so a reboot
automatically resumes the queue.

`s-agents` is currently the single trusted `P000`-`P199` privileged worker
(only `P000`-`P099` has the trusted-worker direct-main exception);
manager/HA split comes later.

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
including the unreachable-endpoint fail-closed path, mandatory doc context
snapshot content/refresh plus missing-doc fail-closed, goal-file/RPC dispatch,
verified push, missing-push, remote-mismatch, timeout, trivial-goal rejection,
P000-P999 band parsing/ordering/push-policy boundaries, P100-P199 preprod and
P200-P999 testing routes, cross-band event metadata/dedup/failure isolation,
and single-consumption/atomic cleanup):

```sh
python3 -m py_compile nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py
python3 nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py --selftest
python3 scripts/test-priority-bands.py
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
