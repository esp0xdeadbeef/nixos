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

    # Real solution commit for p0-done, pushed to remote main.
    (repo / "solution.txt").write_text("done\n", encoding="utf-8")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "fix: solve p0-done", "-m", "acceptance: tests passed")
    solution = git(repo, "rev-parse", "HEAD").stdout.strip()
    git(repo, "push", "-q", "origin", "main")
    state_tasks["p0-done"]["commit"] = solution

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

    print("audit-p0-tasks test passed: failed/running/no-marker/missing-log/explicit-only acceptance stay GAP; done evidence passes; phantom filename tasks excluded")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
