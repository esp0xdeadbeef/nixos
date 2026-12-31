#!/usr/bin/env python3
"""Hermetic test for scripts/audit-p0-tasks.py acceptance/commit evidence."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location(
    "audit_p0_tasks", ROOT / "scripts" / "audit-p0-tasks.py"
)
assert _spec and _spec.loader
audit = importlib.util.module_from_spec(_spec)
sys.modules["audit_p0_tasks"] = audit
_spec.loader.exec_module(audit)


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    env = {
        "GIT_AUTHOR_NAME": "audit-test",
        "GIT_AUTHOR_EMAIL": "audit@test.local",
        "GIT_COMMITTER_NAME": "audit-test",
        "GIT_COMMITTER_EMAIL": "audit@test.local",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CONFIG_SYSTEM": "/dev/null",
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
    }
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        env=env,
        text=True,
        capture_output=True,
        check=check,
    )


def main() -> int:
    work = Path(tempfile.mkdtemp(prefix="audit-p0-test-"))
    repo = work / "repo"
    remote = work / "remote.git"
    jobs = work / "jobs"
    repo.mkdir()
    jobs.mkdir()
    subprocess.run(["git", "init", "--bare", "-q", "-b", "main", str(remote)], check=True)
    subprocess.run(["git", "init", "-q", "-b", "main", str(repo)], check=True)
    git(repo, "remote", "add", "origin", str(remote))
    (repo / "README.md").write_text("seed\n", encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "seed")
    git(repo, "push", "-q", "-u", "origin", "main")

    tasks = []
    state_tasks = {}
    for tid, status in (
        ("p0-failed", "failed"),
        ("p0-running", "running"),
        ("p0-done-no-marker", "done"),
        ("p0-done", "done"),
    ):
        tasks.append(
            {
                "id": tid,
                "repo": "nixos",
                "priority": "P000",
                "subagents": False,
                "task": f"Implement {tid}.",
                "acceptance": "Show test evidence.",
            }
        )
        job_dir = jobs / f"{tid}-1"
        job_dir.mkdir()
        if tid == "p0-failed":
            (job_dir / "worker.log").write_text(
                "starting task p0-failed\ntask failed: refused\n", encoding="utf-8"
            )
        elif tid == "p0-running":
            (job_dir / "worker.log").write_text(
                "starting task p0-running\nattempt 1/7 level=off\n", encoding="utf-8"
            )
        elif tid == "p0-done-no-marker":
            (job_dir / "worker.log").write_text(
                "starting task p0-done-no-marker\ntask failed: pi exited 143\n",
                encoding="utf-8",
            )
        else:
            (job_dir / "worker.log").write_text(
                "starting task p0-done\n[2026-01-01T00:00:00+00:00] task done commit=abc\n",
                encoding="utf-8",
            )
        state_tasks[tid] = {
            "status": status,
            "job_dir": str(job_dir),
            "finished_at": "2026-01-01T00:00:00+00:00",
            "commit": ("HEAD" if tid == "p0-done" else None),
        }

    # A blocked task edited in the queue by the operator after its run must
    # keep its historical goal snapshot valid when the recorded spec_hash
    # still matches the goal/context files the worker ran.
    edited_tid = "p0-blocked-edited"
    tasks.append(
        {
            "id": edited_tid,
            "repo": "nixos",
            "priority": "P000",
            "subagents": False,
            "task": "Updated operator task text.",
            "acceptance": "Updated acceptance criteria.",
        }
    )
    edited_job = jobs / f"{edited_tid}-1"
    edited_job.mkdir()
    edited_goal = (
        "# Immutable P0 goal\n\n"
        "## Task (immutable)\nOld operator task text.\n\n"
        "## Acceptance (immutable)\nOld acceptance criteria.\n\n"
        "## Execution rules (immutable)\nPush to main.\n"
    )
    edited_context = (
        "===== BEGIN MANDATORY P0 DOC docs/agent-watchers.md =====\n"
        "watchers fixture\n"
        "===== END MANDATORY P0 DOC docs/agent-watchers.md =====\n"
    )
    (edited_job / "goal.md").write_text(edited_goal, encoding="utf-8")
    (edited_job / "p0-context.md").write_text(edited_context, encoding="utf-8")
    edited_spec = __import__("hashlib").sha256(
        (edited_goal + edited_context).encode("utf-8")
    ).hexdigest()
    state_tasks[edited_tid] = {
        "status": "blocked",
        "job_dir": str(edited_job),
        "goal_file": str(edited_job / "goal.md"),
        "context_file": str(edited_job / "p0-context.md"),
        "spec_hash": edited_spec,
        "finished_at": "2026-01-01T00:00:00+00:00",
    }

    # Real solution commit for p0-done, pushed to remote main.
    (repo / "solution.txt").write_text("done\n", encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "fix: solve p0-done", "-m", "acceptance: tests passed")
    solution = git(repo, "rev-parse", "HEAD").stdout.strip()
    git(repo, "push", "-q", "origin", "main")
    state_tasks["p0-done"]["commit"] = solution
    (jobs / "p0-done-1" / "worker.log").write_text(
        f"starting task p0-done repo nixos\n"
        f"[2026-01-01T00:00:00+00:00] task done commit={solution} spec=abc\n",
        encoding="utf-8",
    )

    # Queue consume/requeue commit referencing p0-failed must not count as
    # solution evidence for the failed task.
    (repo / "queue.txt").write_text("requeue\n", encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "chore(agent-queue): consume p0-failed")
    git(repo, "push", "-q", "origin", "main")

    queue = work / "queue.json"
    queue.write_text(json.dumps({"tasks": tasks}, indent=2) + "\n", encoding="utf-8")
    (repo / "agent-queue").mkdir(parents=True, exist_ok=True)
    (repo / "agent-queue" / "queue.json").write_text(
        queue.read_text(encoding="utf-8"), encoding="utf-8"
    )
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "chore(agent-queue): seed queue fixture")
    git(repo, "push", "-q", "origin", "main")

    # References to filenames/services (not task IDs) must not invent phantom
    # P0 tasks in the audit.
    (repo / "docs").mkdir(parents=True, exist_ok=True)
    (repo / "docs" / "p0-breakglass.md").write_text("docs\n", encoding="utf-8")
    (repo / "docs" / "p0-context.md").write_text("context\n", encoding="utf-8")
    (repo / "docs" / "agent-watchers.md").write_text("watchers\n", encoding="utf-8")
    worker_source = (
        repo / "nixos" / "virtual-machine" / "nixos-shell-vm" / "s-agents" / "agent-queue.py"
    )
    worker_source.parent.mkdir(parents=True, exist_ok=True)
    worker_source.write_text(
        'P0_MANDATORY_DOCS = ("docs/agent-watchers.md",)\n', encoding="utf-8"
    )
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "fix: align p0-cleanup-verifier and audit-p0-tasks docs", "-m",
        "Update docs/p0-breakglass.md, docs/p0-context.md and p0-cleanup-verifier.service notes.")
    git(repo, "push", "-q", "origin", "main")
    state = work / "state.json"
    state.write_text(json.dumps({"tasks": state_tasks}, indent=2) + "\n", encoding="utf-8")

    proc = subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts" / "audit-p0-tasks.py"),
            "--repo",
            str(repo),
            "--queue",
            str(queue),
            "--state",
            str(state),
            "--jobs-dir",
            str(jobs),
        ],
        text=True,
        capture_output=True,
        check=False,
    )
    out = proc.stdout
    assert proc.returncode == 0, (proc.returncode, out, proc.stderr)
    blocks = {}
    for block in out.split("TASK ")[1:]:
        tid = block.splitlines()[0].strip()
        blocks[tid] = block

    for tid in ("p0-failed", "p0-running", "p0-done-no-marker"):
        assert "acceptance: PASS" not in blocks[tid], blocks[tid]
        assert "acceptance: GAP" in blocks[tid], blocks[tid]
        assert "commit: GAP" in blocks[tid], blocks[tid]
        assert "main: PASS" not in blocks[tid], blocks[tid]

    assert "acceptance: PASS" in blocks["p0-done"], blocks["p0-done"]
    assert "main: PASS" in blocks["p0-done"], blocks["p0-done"]
    assert "remote: PASS" in blocks["p0-done"], blocks["p0-done"]
    assert "goal-spec: PASS" in blocks[edited_tid], blocks[edited_tid]
    assert "goal-spec: FAIL" not in blocks[edited_tid], blocks[edited_tid]
    assert "spec-binding: PASS spec_hash" in blocks[edited_tid], blocks[edited_tid]
    assert "acceptance: GAP task status=blocked" in blocks[edited_tid], blocks[edited_tid]

    for phantom in ("p0-tasks", "p0-breakglass", "p0-context", "p0-cleanup-verifier"):
        assert phantom not in blocks, f"phantom task {phantom} appeared in audit: {out}"

    # An explicit acceptance file must not turn a failed/running task into PASS.
    explicit = work / "acceptance-evidence.txt"
    explicit.write_text("looks green\n", encoding="utf-8")
    for tid in ("p0-failed", "p0-running", "p0-done-no-marker"):
        proc_explicit = subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts" / "audit-p0-tasks.py"),
                "--repo",
                str(repo),
                "--queue",
                str(queue),
                "--state",
                str(state),
                "--jobs-dir",
                str(jobs),
                "--task-id",
                tid,
                "--acceptance-evidence",
                str(explicit),
            ],
            text=True,
            capture_output=True,
            check=False,
        )
        explicit_block = {
            block.splitlines()[0].strip(): block
            for block in proc_explicit.stdout.split("TASK ")[1:]
        }
        assert "acceptance: PASS" not in explicit_block[tid], explicit_block[tid]
        assert "acceptance: GAP" in explicit_block[tid], explicit_block[tid]

    # A job directory for a longer task id sharing this task's prefix must not
    # satisfy acceptance evidence (p0-done must not match p0-done-extra-*).
    prefix_jobs = work / "prefix-jobs"
    other_job = prefix_jobs / "p0-done-extra-123456"
    other_job.mkdir(parents=True)
    (other_job / "worker.log").write_text(
        "starting task p0-done-extra\n[2026-01-01T00:00:00+00:00] task done commit=deadbeef\n",
        encoding="utf-8",
    )
    prefix_ok, prefix_note = audit.acceptance_evidence(
        "p0-done",
        {"status": "done"},
        prefix_jobs,
        None,
        None,
        repo,
    )
    assert not prefix_ok, f"prefix-colliding job log satisfied acceptance: {prefix_note}"

    # A done task whose recorded job_dir has no worker.log must not fall back to
    # an explicit evidence file or matching job logs without a done marker.
    missing_log_dir = work / "missing-log-job"
    missing_log_dir.mkdir()
    missing_ok, missing_note = audit.acceptance_evidence(
        "p0-missing-log",
        {"status": "done", "job_dir": str(missing_log_dir)},
        jobs,
        explicit,
        None,
        repo,
    )
    assert not missing_ok, f"missing worker.log accepted explicit evidence: {missing_note}"

    # A done task with no job_dir but a matching job log lacking a done marker
    # must stay GAP even when an explicit evidence file is supplied.
    failed_jobs = work / "failed-jobs"
    failed_job = failed_jobs / "p0-done-stale-123"
    failed_job.mkdir(parents=True)
    (failed_job / "worker.log").write_text(
        "starting task p0-done-stale\ntask failed: refused\n", encoding="utf-8"
    )
    no_marker_ok, no_marker_note = audit.acceptance_evidence(
        "p0-done-stale",
        {"status": "done"},
        failed_jobs,
        explicit,
        None,
        repo,
    )
    assert not no_marker_ok, f"fallback evidence accepted without done marker: {no_marker_note}"

    # A done marker must belong to this task and match the recorded solution
    # commit; mismatched/foreign logs and a later failure stay GAP.
    mismatch_dir = work / "mismatch-job"
    mismatch_dir.mkdir()
    (mismatch_dir / "worker.log").write_text(
        "starting task p0-mismatch repo nixos\n"
        "[2026-01-01T00:00:00+00:00] task done commit=deadbeef\n",
        encoding="utf-8",
    )
    mismatch_ok, mismatch_note = audit.acceptance_evidence(
        "p0-mismatch",
        {"status": "done", "job_dir": str(mismatch_dir), "commit": solution},
        jobs,
        None,
        solution,
        repo,
    )
    assert not mismatch_ok, f"mismatched commit accepted: {mismatch_note}"
    foreign_dir = work / "foreign-job"
    foreign_dir.mkdir()
    (foreign_dir / "worker.log").write_text(
        "starting task p0-other repo nixos\n"
        f"[2026-01-01T00:00:00+00:00] task done commit={solution}\n",
        encoding="utf-8",
    )
    foreign_ok, foreign_note = audit.acceptance_evidence(
        "p0-foreign",
        {"status": "done", "job_dir": str(foreign_dir), "commit": solution},
        jobs,
        None,
        solution,
        repo,
    )
    assert not foreign_ok, f"foreign task log accepted: {foreign_note}"
    later_fail_dir = work / "later-fail-job"
    later_fail_dir.mkdir()
    (later_fail_dir / "worker.log").write_text(
        "starting task p0-later-fail repo nixos\n"
        f"[2026-01-01T00:00:00+00:00] task done commit={solution}\n"
        "[2026-01-01T00:01:00+00:00] task failed: late failure\n",
        encoding="utf-8",
    )
    later_ok, later_note = audit.acceptance_evidence(
        "p0-later-fail",
        {"status": "done", "job_dir": str(later_fail_dir), "commit": solution},
        jobs,
        None,
        solution,
        repo,
    )
    assert not later_ok, f"log ending in failure accepted: {later_note}"

    # A task-done marker without a commit, or a final done marker that points
    # at a different commit, must not satisfy a recorded solution commit.
    no_commit_dir = work / "no-commit-marker-job"
    no_commit_dir.mkdir()
    (no_commit_dir / "worker.log").write_text(
        "starting task p0-no-commit-marker repo nixos\n"
        "[2026-01-01T00:00:00+00:00] task done\n",
        encoding="utf-8",
    )
    no_commit_ok, no_commit_note = audit.acceptance_evidence(
        "p0-no-commit-marker",
        {
            "status": "done",
            "job_dir": str(no_commit_dir),
            "commit": solution,
        },
        jobs,
        None,
        solution,
        repo,
    )
    assert not no_commit_ok, (
        f"commitless done marker accepted: {no_commit_note}"
    )
    two_markers_dir = work / "two-marker-job"
    two_markers_dir.mkdir()
    (two_markers_dir / "worker.log").write_text(
        "starting task p0-two-markers repo nixos\n"
        f"[2026-01-01T00:00:00+00:00] task done commit={solution}\n"
        "[2026-01-01T00:01:00+00:00] task done commit=deadbeef\n",
        encoding="utf-8",
    )
    two_markers_ok, two_markers_note = audit.acceptance_evidence(
        "p0-two-markers",
        {
            "status": "done",
            "job_dir": str(two_markers_dir),
            "commit": solution,
        },
        jobs,
        None,
        solution,
        repo,
    )
    assert not two_markers_ok, (
        f"final mismatched done marker accepted: {two_markers_note}"
    )
    restarted_dir = work / "restarted-job"
    restarted_dir.mkdir()
    (restarted_dir / "worker.log").write_text(
        "starting task p0-restarted repo nixos\n"
        f"[2026-01-01T00:00:00+00:00] task done commit={solution}\n"
        "starting task p0-restarted repo nixos\n"
        "[2026-01-01T00:01:00+00:00] attempt 1/7 level=off\n",
        encoding="utf-8",
    )
    restarted_ok, restarted_note = audit.acceptance_evidence(
        "p0-restarted",
        {
            "status": "done",
            "job_dir": str(restarted_dir),
            "commit": solution,
        },
        jobs,
        None,
        solution,
        repo,
    )
    assert not restarted_ok, (
        f"truncated later restart accepted earlier done marker: {restarted_note}"
    )

    # Immutable task text may mention a public URL; extra URLs/credentials in
    # the written goal still fail closed.
    goal_url_task = {
        "id": "p0-goal-url",
        "repo": "nixos",
        "priority": "P000",
        "subagents": False,
        "task": (
            "Inspect the public docs at https://public.example.invalid/docs and "
            "fix the initialClusterToken=cfg-value setting."
        ),
        "acceptance": "Run the check and show output.",
    }
    goal_url_path = work / "goal-url.md"
    goal_prefix = (
        "# Goal\n\n## Task (immutable)\n"
        + goal_url_task["task"]
        + "\n\n## Acceptance (immutable)\n"
        + goal_url_task["acceptance"]
        + "\n\n## Execution rules (immutable)\nNo extra URLs.\n"
    )
    goal_url_path.write_text(goal_prefix, encoding="utf-8")
    goal_ok, goal_note = audit.goal_file_check(goal_url_path, goal_url_task)
    assert goal_ok, f"public URL from immutable task failed goal check: {goal_note}"
    historical_ok, historical_note = audit.goal_file_check(goal_url_path, {})
    assert historical_ok, (
        f"historical goal without queue metadata failed goal check: {historical_note}"
    )
    goal_url_path.write_text(
        goal_prefix + "leak=https://private.example.invalid/x\n",
        encoding="utf-8",
    )
    goal_extra_ok, goal_extra_note = audit.goal_file_check(goal_url_path, goal_url_task)
    assert not goal_extra_ok, f"extra URL in goal accepted: {goal_extra_note}"
    goal_cred_path = work / "goal-cred.md"
    goal_cred_path.write_text(
        goal_prefix + "psk=leaked-value\n",
        encoding="utf-8",
    )
    goal_cred_ok, goal_cred_note = audit.goal_file_check(goal_cred_path, goal_url_task)
    assert not goal_cred_ok, f"credential assignment in goal accepted: {goal_cred_note}"

    # Historical mandatory-doc snapshots captured under the renamed doc's
    # symlink alias still satisfy the context contract; a genuinely missing
    # doc still fails.
    legacy_context = work / "legacy-context.md"
    legacy_context.write_text(
        "===== BEGIN MANDATORY P0 DOC docs/p0-breakglass.md x =====\n"
        "doc\n===== END MANDATORY P0 DOC docs/p0-breakglass.md =====\n",
        encoding="utf-8",
    )
    legacy_ctx_ok, legacy_ctx_note = audit.context_snapshot_check(
        legacy_context, ["docs/p0xx-breakglass.md"]
    )
    assert legacy_ctx_ok, f"legacy doc alias snapshot failed: {legacy_ctx_note}"
    missing_context = work / "missing-context.md"
    missing_context.write_text(
        "===== BEGIN MANDATORY P0 DOC docs/agent-watchers.md x =====\n"
        "doc\n===== END MANDATORY P0 DOC docs/agent-watchers.md =====\n",
        encoding="utf-8",
    )
    missing_ctx_ok, _missing_ctx_note = audit.context_snapshot_check(
        missing_context, ["docs/p0xx-breakglass.md"]
    )
    assert not missing_ctx_ok, "missing mandatory doc accepted via alias"

    # Unit-level guard: consume commits are filtered from history evidence and
    # filename-like prose is filtered by the canonical allowed task IDs.
    history = audit.history_task_ids(repo)
    assert "p0-failed" not in history, history
    assert "p0-done" in history, history
    allowed = set(audit.queue_history_task_ids(repo)) | {t["id"] for t in tasks}
    filtered = audit.history_task_ids(repo, allowed)
    assert "p0-done" in filtered, filtered
    for phantom in ("p0-tasks", "p0-breakglass", "p0-context", "p0-cleanup-verifier"):
        assert phantom not in filtered, filtered

    # A commitless done marker must stay GAP even when no expected commit is
    # supplied by the caller.
    commitless_dir = work / "commitless-no-expect-job"
    commitless_dir.mkdir()
    (commitless_dir / "worker.log").write_text(
        "starting task p0-commitless-no-expect repo nixos\n"
        "[2026-01-01T00:00:00+00:00] task done\n",
        encoding="utf-8",
    )
    commitless_ok, commitless_note = audit.acceptance_evidence(
        "p0-commitless-no-expect",
        {"status": "done", "job_dir": str(commitless_dir)},
        jobs,
        None,
        None,
        repo,
    )
    assert not commitless_ok, (
        f"commitless done marker accepted without expected commit: {commitless_note}"
    )

    # A task-done marker naming a commit that does not exist in the checkout
    # must stay GAP even when no expected commit is supplied by state.
    bogus_marker_dir = work / "bogus-marker-job"
    bogus_marker_dir.mkdir()
    (bogus_marker_dir / "worker.log").write_text(
        "starting task p0-bogus-marker repo nixos\n"
        "[2026-01-01T00:00:00+00:00] task done commit=deadbeef\n",
        encoding="utf-8",
    )
    bogus_ok, bogus_note = audit.acceptance_evidence(
        "p0-bogus-marker",
        {"status": "done", "job_dir": str(bogus_marker_dir)},
        jobs,
        None,
        None,
        repo,
    )
    assert not bogus_ok, f"nonexistent done-marker commit accepted: {bogus_note}"

    # Recorded spec_hash and context_docs manifest must match the on-disk
    # goal/context files; a swapped or tampered snapshot must FAIL binding.
    binding_dir = work / "binding-job"
    binding_dir.mkdir()
    binding_goal = binding_dir / "goal.md"
    binding_context = binding_dir / "p0-context.md"
    doc_text = "# mandatory doc\ncontent line\n"
    doc_sha = __import__("hashlib").sha256(doc_text.encode()).hexdigest()
    binding_goal.write_text("# Goal\nimmutable task\n", encoding="utf-8")
    binding_context.write_text(
        f"===== BEGIN MANDATORY P0 DOC docs/agent-watchers.md sha256={doc_sha} =====\n"
        + doc_text
        + "===== END MANDATORY P0 DOC docs/agent-watchers.md =====\n",
        encoding="utf-8",
    )
    spec_hash = __import__("hashlib").sha256(
        (binding_goal.read_text(encoding="utf-8") + binding_context.read_text(encoding="utf-8")).encode("utf-8")
    ).hexdigest()
    binding_entry = {
        "status": "done",
        "spec_hash": spec_hash,
        "context_docs": [
            {
                "path": "docs/agent-watchers.md",
                "bytes": len(doc_text.encode()),
                "sha256": doc_sha,
            }
        ],
    }
    bind_ok, bind_note = audit.recorded_spec_check(
        binding_goal, binding_context, binding_entry
    )
    assert bind_ok, f"matching recorded spec binding failed: {bind_note}"
    wrong_spec = dict(binding_entry, spec_hash="0" * 64)
    bad_spec_ok, _bad_spec_note = audit.recorded_spec_check(
        binding_goal, binding_context, wrong_spec
    )
    assert not bad_spec_ok, "mismatched recorded spec_hash accepted"
    wrong_doc = dict(
        binding_entry,
        context_docs=[
            {
                "path": "docs/agent-watchers.md",
                "bytes": len(doc_text.encode()),
                "sha256": "1" * 64,
            }
        ],
    )
    bad_doc_ok, _bad_doc_note = audit.recorded_spec_check(
        binding_goal, binding_context, wrong_doc
    )
    assert not bad_doc_ok, "mismatched context_docs manifest accepted"
    tampered_context = binding_dir / "p0-context-tampered.md"
    tampered_context.write_text(
        f"===== BEGIN MANDATORY P0 DOC docs/agent-watchers.md sha256={doc_sha} =====\n"
        "tampered doc\n"
        "===== END MANDATORY P0 DOC docs/agent-watchers.md =====\n",
        encoding="utf-8",
    )
    tampered_ok, _tampered_note = audit.recorded_spec_check(
        binding_goal, tampered_context, binding_entry
    )
    assert not tampered_ok, "tampered context snapshot content accepted by manifest check"

    # An operator-edited queue task must not fall back to a historical goal
    # snapshot unless the state ledger records a spec_hash/context binding.
    unbound_dir = work / "unbound-job"
    unbound_dir.mkdir()
    (unbound_dir / "goal.md").write_text(
        "# Goal\n\n## Task (immutable)\nOld task text.\n\n"
        "## Acceptance (immutable)\nOld acceptance.\n",
        encoding="utf-8",
    )
    unbound_queue = work / "unbound-queue.json"
    unbound_queue.write_text(
        json.dumps(
            {
                "tasks": [
                    {
                        "id": "p0-unbound",
                        "repo": "nixos",
                        "priority": "P000",
                        "subagents": False,
                        "task": "New operator task text.",
                        "acceptance": "New acceptance text.",
                    }
                ]
            }
        ),
        encoding="utf-8",
    )
    unbound_state = work / "unbound-state.json"
    unbound_state.write_text(
        json.dumps(
            {
                "tasks": {
                    "p0-unbound": {
                        "status": "blocked",
                        "job_dir": str(unbound_dir),
                        "goal_file": str(unbound_dir / "goal.md"),
                    }
                }
            }
        ),
        encoding="utf-8",
    )
    proc_unbound = subprocess.run(
        [
            sys.executable,
            str(ROOT / "scripts" / "audit-p0-tasks.py"),
            "--repo",
            str(repo),
            "--queue",
            str(unbound_queue),
            "--state",
            str(unbound_state),
            "--jobs-dir",
            str(jobs),
        ],
        text=True,
        capture_output=True,
        check=False,
    )
    assert proc_unbound.returncode == 1, (proc_unbound.returncode, proc_unbound.stdout, proc_unbound.stderr)
    unbound_block = {
        block.splitlines()[0].strip(): block
        for block in proc_unbound.stdout.split("TASK ")[1:]
    }["p0-unbound"]
    assert "goal-spec: FAIL" in unbound_block, unbound_block
    assert "goal-spec: PASS" not in unbound_block, unbound_block

    print("audit-p0-tasks test passed: failed/running/no-marker/missing-log/explicit-only acceptance stay GAP; commitless/nonexistent done marker and tampered spec/context binding stay FAIL; done evidence passes; phantom filename tasks excluded")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
