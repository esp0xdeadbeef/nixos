#!/usr/bin/env python3
"""Queue a P000 self-repair task when p0-cleanup-verifier enters failed state.

This runs from systemd's OnFailure= hook and deliberately does not import the
verifier, so a broken verifier script can still trigger its own repair.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_STATE_DIR = Path(
    os.environ.get("AGENT_QUEUE_STATE_DIR", "/persist/agent-queue")
)
DEFAULT_GOALS_DIR = Path(
    os.environ.get("AGENT_QUEUE_GOALS_DIR", str(DEFAULT_STATE_DIR / "goals"))
)
DEFAULT_STATE_FILE = DEFAULT_STATE_DIR / "state.json"
DEFAULT_QUEUE_FILE = Path(
    os.environ.get(
        "P0_CLEANUP_REPAIR_QUEUE",
        "/persist/home/deadbeef/github/agent-queue/agent-queue/queue.json",
    )
)
PREFIX = "p0-cleanup-verifier-repair"
TASK_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")
TERMINAL_STATUSES = {"done", "failed", "blocked", "completed"}
# Same redaction contract as cleanup-verifier: no URLs, query strings, or
# credential-looking values ever reach a queued task prompt or log.
URL_RE = re.compile(r"\b[A-Za-z][A-Za-z0-9+.-]*://[^\s'\"<>]+")
QUERY_RE = re.compile(r"\?[^\s'\"<>]+")
CREDENTIAL_RE = re.compile(
    r"(?i)\b(psk|token|password|passwd|secret|api[_-]?key)\s*[:=]\s*\S+"
)
# A fixer-created finding must never recursively dispatch another fixer.
FIXER_FINDING_PREFIX = "fixer-remediation-"


def sanitize(text: object, limit: int = 600) -> str:
    cleaned = URL_RE.sub("<url>", str(text))
    cleaned = QUERY_RE.sub("", cleaned)
    cleaned = CREDENTIAL_RE.sub(r"\1=<redacted>", cleaned)
    return " ".join(cleaned.split())[:limit]

TASK_TEXT = (
    "p0-cleanup-verifier.service on s-agents failed. Read the latest fail record "
    "in /persist/agent-queue/p0-cleanup-verifier.jsonl and /persist/agent-queue/jobs, "
    "then fix the verifier itself and the s-agents wiring in this nixos repo so the "
    "verification passes and the failure alert path works. Push the P000 fix to main. "
    "Then deploy s-agents from s-sigma per the private agent-queue repo docs/p0xx-breakglass.md: rsync a clean "
    "checkout of the fixed repo to a directory on s-sigma and run "
    "`sudo vm-update s-agents <rsynced-dir>` (or `sudo vm-rollout s-agents` after the "
    "hypervisor generation admits the candidate), completing the queue-drain and "
    "boot/decryption gate first."
)
ACCEPTANCE_TEXT = (
    "Show the fix pushed to main; cleanup-verifier.py --selftest passes and a manual "
    "p0-cleanup-verifier.service run exits 0; s-agents is deployed from the rsynced "
    "checkout on s-sigma via vm-update/vm-rollout, p0-cleanup-verifier.service/timer "
    "and agent-queue are active, and queue/state data are intact."
)


def load_tasks(state_file: Path) -> dict:
    try:
        state = json.loads(state_file.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}
    tasks = state.get("tasks") if isinstance(state, dict) else None
    return tasks if isinstance(tasks, dict) else {}


def load_queue_ids(queue_file: Path | None) -> set[str]:
    if queue_file is None or not queue_file.is_file():
        return set()
    try:
        data = json.loads(queue_file.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return set()
    tasks = data.get("tasks") if isinstance(data, dict) else data
    if not isinstance(tasks, list):
        return set()
    return {
        task.get("id")
        for task in tasks
        if isinstance(task, dict) and isinstance(task.get("id"), str)
    }


def load_remote_queue_ids(queue_file: Path | None) -> set[str]:
    """Read the same queue file from origin/main when git is available.

    The repair helper runs on the persistent checkout, which can lag
    origin/main (or be dirty). A failed repair task remains queued and is
    retried by the worker, so a stale local queue must not hide it and cause a
    duplicate repair trigger.
    """
    if queue_file is None or not queue_file.is_file():
        return set()
    git_bin = shutil.which("git")
    if not git_bin:
        return set()
    repo = queue_file.parent.parent
    try:
        rel = queue_file.relative_to(repo).as_posix()
    except ValueError:
        return set()
    try:
        proc = subprocess.run(
            [git_bin, "-C", str(repo), "show", f"refs/remotes/origin/main:{rel}"],
            text=True,
            capture_output=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return set()
    if proc.returncode != 0:
        return set()
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return set()
    tasks = data.get("tasks") if isinstance(data, dict) else data
    if not isinstance(tasks, list):
        return set()
    return {
        task.get("id")
        for task in tasks
        if isinstance(task, dict) and isinstance(task.get("id"), str)
    }


def repair_pending(
    goals_dir: Path,
    state_file: Path,
    queue_file: Path | None = None,
) -> bool:
    if goals_dir.is_dir() and any(
        entry.is_file() and entry.name.startswith(PREFIX + "-")
        for entry in goals_dir.iterdir()
    ):
        return True
    # A failed repair task stays in the queue for retry (state status is
    # terminal "failed", but the queue entry is still pending). Ignore entries
    # the ledger already consumed: a dirty/lagging persistent checkout can
    # still show a completed repair task in its local queue file.
    tasks = load_tasks(state_file)
    queued_ids = load_queue_ids(queue_file) | load_remote_queue_ids(queue_file)
    for task_id in queued_ids:
        if not task_id.startswith(PREFIX):
            continue
        entry = tasks.get(task_id)
        if isinstance(entry, dict) and entry.get("status") in {"done", "completed"}:
            continue
        return True
    for task_id, entry in tasks.items():
        if not isinstance(task_id, str) or not task_id.startswith(PREFIX):
            continue
        if isinstance(entry, dict) and entry.get("status") not in TERMINAL_STATUSES:
            return True
    return False


def enqueue_repair(
    goals_dir: Path,
    state_file: Path,
    stamp: str | None = None,
    queue_file: Path | None = None,
) -> Path | None:
    if repair_pending(goals_dir, state_file, queue_file):
        return None
    stamp = stamp or datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    tasks = load_tasks(state_file)
    base = f"{PREFIX}-{stamp}"
    task_id = base
    suffix = 2
    while task_id in tasks or (goals_dir / f"{task_id}.json").exists():
        task_id = f"{base}-{suffix}"
        suffix += 1
    if not TASK_ID_RE.match(task_id):
        raise ValueError(f"invalid task id {task_id!r}")
    # Optional sanitized stale-state context from a bounded fixer dispatch.
    fixer_context = sanitize(os.environ.get("P0_CLEANUP_FIXER_CONTEXT", ""), 600)
    if FIXER_FINDING_PREFIX in fixer_context:
        # Loop guard: refuse to re-dispatch on a fixer-created finding.
        return None
    task_text = TASK_TEXT
    if fixer_context:
        task_text = (
            TASK_TEXT
            + "\n\nSanitized stale-state context from the cleanup verifier:\n"
            + fixer_context
        )
    task = {
        "id": task_id,
        "repo": "nixos",
        "priority": "P000",
        "branch": "main",
        "subagents": False,
        "requester": "p0-cleanup-verifier",
        "origin": "cleanup-verifier",
        "notify": ["operator", "p000-queue"],
        "task": task_text,
        "acceptance": ACCEPTANCE_TEXT,
    }
    goals_dir.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix="." + PREFIX + "-", dir=goals_dir)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(task, indent=2) + "\n")
        os.chmod(tmp_name, 0o644)
        target = goals_dir / f"{task_id}.json"
        os.replace(tmp_name, target)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return target


def selftest() -> int:
    work = Path(tempfile.mkdtemp(prefix="cleanup-verifier-repair-selftest-"))
    try:
        goals = work / "goals"
        state_file = work / "state.json"
        first = enqueue_repair(goals, state_file, stamp="20261230T120000Z")
        assert first is not None and first.is_file()
        task = json.loads(first.read_text(encoding="utf-8"))
        assert task["id"] == f"{PREFIX}-20261230T120000Z"
        assert TASK_ID_RE.match(task["id"])
        assert task["priority"] == "P000" and task["repo"] == "nixos"
        assert task["branch"] == "main" and task["subagents"] is False
        assert len(task["task"]) > 80 and len(task["acceptance"]) > 80
        assert "vm-update s-agents" in task["task"]

        assert enqueue_repair(goals, state_file, stamp="20261230T120001Z") is None
        assert len(list(goals.iterdir())) == 1

        first.unlink()
        state_file.write_text(
            json.dumps({"tasks": {f"{PREFIX}-running": {"status": "running"}}}),
            encoding="utf-8",
        )
        assert enqueue_repair(goals, state_file, stamp="20261230T120002Z") is None

        state_file.write_text(
            json.dumps({"tasks": {f"{PREFIX}-old": {"status": "failed"}}}),
            encoding="utf-8",
        )
        queue_file = work / "queue.json"
        queue_file.write_text(
            json.dumps({"tasks": [{"id": f"{PREFIX}-still-queued"}]}),
            encoding="utf-8",
        )
        assert enqueue_repair(
            goals, state_file, stamp="20261230T120002Z", queue_file=queue_file
        ) is None

        # A failed repair task still pending on origin/main must block a new
        # trigger even when the dirty local checkout's queue file lags behind.
        git_repo = work / "lagging-repo"
        (git_repo / "agent-queue").mkdir(parents=True)
        remote_queue = git_repo / "agent-queue" / "queue.json"
        pending_id = f"{PREFIX}-pending-remote"
        remote_queue.write_text(
            json.dumps({"tasks": [{"id": pending_id}]}),
            encoding="utf-8",
        )
        git_env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "repair-test",
            "GIT_AUTHOR_EMAIL": "repair@test.localhost",
            "GIT_COMMITTER_NAME": "repair-test",
            "GIT_COMMITTER_EMAIL": "repair@test.localhost",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_SYSTEM": "/dev/null",
        }
        subprocess.run(
            ["git", "-C", str(git_repo), "init", "-q", "-b", "main"],
            env=git_env, check=True,
        )
        subprocess.run(
            ["git", "-C", str(git_repo), "add", "-A"], env=git_env, check=True
        )
        subprocess.run(
            ["git", "-C", str(git_repo), "commit", "-q", "-m", "remote pending"],
            env=git_env, check=True,
        )
        subprocess.run(
            [
                "git", "-C", str(git_repo), "update-ref",
                "refs/remotes/origin/main", "HEAD",
            ],
            env=git_env, check=True,
        )
        # Local working tree lags: pending task is absent locally.
        remote_queue.write_text(
            json.dumps({"tasks": [{"id": "unrelated-local-task"}]}),
            encoding="utf-8",
        )
        state_file.write_text(
            json.dumps({"tasks": {pending_id: {"status": "failed"}}}),
            encoding="utf-8",
        )
        assert enqueue_repair(
            goals, state_file, stamp="20261230T120002Z", queue_file=remote_queue
        ) is None, "pending remote repair task did not dedupe trigger"

        # A completed repair task still present in a lagging local queue file
        # must not block future repair triggers forever.
        state_file.write_text(
            json.dumps({"tasks": {f"{PREFIX}-consumed": {"status": "done"}}}),
            encoding="utf-8",
        )
        queue_file.write_text(
            json.dumps({"tasks": [{"id": f"{PREFIX}-consumed"}]}),
            encoding="utf-8",
        )
        second = enqueue_repair(
            goals, state_file, stamp="20261230T120003Z", queue_file=queue_file
        )
        assert second is not None and second.is_file(), (
            "consumed repair entry in stale local queue blocked new repair"
        )
        assert json.loads(second.read_text(encoding="utf-8"))["id"] != task["id"]

        queue_file.write_text(
            json.dumps({"tasks": [{"id": "unrelated-task"}]}),
            encoding="utf-8",
        )

        # Sanitized stale-state context from a bounded fixer dispatch is
        # embedded in the queued task, with URLs/credentials redacted.
        second.unlink()
        os.environ["P0_CLEANUP_FIXER_CONTEXT"] = (
            "stale cleanup refused-lock-held: task-a https://private.example/x?token=abc"
        )
        try:
            third = enqueue_repair(
                goals, state_file, stamp="20261230T120004Z", queue_file=queue_file
            )
            assert third is not None and third.is_file()
            third_task = json.loads(third.read_text(encoding="utf-8"))
            assert "stale cleanup refused-lock-held" in third_task["task"], (
                "fixer context missing from repair task"
            )
            assert "://" not in third_task["task"] and "token=abc" not in third_task["task"], (
                f"secret/url leaked into fixer task: {third_task['task']!r}"
            )
            third.unlink()

            # Loop guard: a fixer-created finding must not re-dispatch.
            os.environ["P0_CLEANUP_FIXER_CONTEXT"] = (
                f"{FIXER_FINDING_PREFIX}stale cleanup failed: recursive"
            )
            assert enqueue_repair(
                goals, state_file, stamp="20261230T120005Z", queue_file=queue_file
            ) is None, "fixer-created finding re-dispatched"
        finally:
            os.environ.pop("P0_CLEANUP_FIXER_CONTEXT", None)
        print("cleanup-verifier-repair self-test passed")
        return 0
    except Exception as exc:
        print(f"cleanup-verifier-repair self-test FAILED: {exc}", file=sys.stderr)
        return 1
    finally:
        import shutil

        shutil.rmtree(work, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goals-dir", default=str(DEFAULT_GOALS_DIR))
    parser.add_argument("--state", default=str(DEFAULT_STATE_FILE))
    parser.add_argument("--queue", default=str(DEFAULT_QUEUE_FILE))
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args(argv)
    if args.selftest:
        return selftest()
    created = enqueue_repair(
        Path(args.goals_dir), Path(args.state), queue_file=Path(args.queue)
    )
    if created is None:
        print("cleanup-verifier repair task already queued or running")
    else:
        print(f"queued cleanup-verifier repair task: {created}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
