#!/usr/bin/env python3
"""Long-running P0 agent queue worker on s-agents.

Polls agent-queue/queue.json from a GitHub repo (Forgejo later), claims one
task at a time, runs `pi --print` in a fresh clone of the target repository,
and records results in /persist/agent-queue/state.json.

This is deliberately a small serial worker, not a scheduler. The queue file is
operator-owned; tasks are immutable once started and are keyed by `id`.
"""

from __future__ import annotations

import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

STATE_DIR = Path(os.environ.get("AGENT_QUEUE_STATE_DIR", "/persist/agent-queue"))
REPO = os.environ.get("AGENT_QUEUE_REPO", "esp0xdeadbeef/nixos")
QUEUE_PATH = os.environ.get("AGENT_QUEUE_PATH", "agent-queue/queue.json")
BRANCH = os.environ.get("AGENT_QUEUE_BRANCH", "main")
POLL_SECONDS = int(os.environ.get("AGENT_QUEUE_POLL_SECONDS", "30"))
MODEL = os.environ.get("AGENT_QUEUE_MODEL", "deepseek-flash")
TIMEOUT_SECONDS = int(os.environ.get("AGENT_QUEUE_TIMEOUT_SECONDS", "3600"))
PI = os.environ.get("AGENT_QUEUE_PI", "pi")
HOME = Path(os.environ.get("HOME", "/home/deadbeef"))
GH_TOKEN_FILE = Path(os.environ.get("AGENT_QUEUE_GH_TOKEN_FILE", "/run/secrets/gh-token"))
DEEPSEEK_KEY_FILE = Path(
    os.environ.get(
        "AGENT_QUEUE_DEEPSEEK_KEY_FILE",
        str(HOME / ".config/sops-nix/secrets/deepseek-api"),
    )
)
PAUSE_FILE = STATE_DIR / "PAUSE"
STATE_FILE = STATE_DIR / "state.json"
CURRENT_PID_FILE = STATE_DIR / "current.pid"
LOCK_FILE = STATE_DIR / ".lock"
TASK_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def env() -> dict[str, str]:
    e = os.environ.copy()
    e.setdefault("HOME", str(HOME))
    e["PATH"] = (
        "/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:"
        + e.get("PATH", "/usr/bin:/bin")
    )
    e["PI_TELEMETRY"] = "0"
    e["PI_SKIP_VERSION_CHECK"] = "1"
    if GH_TOKEN_FILE.is_file() and not e.get("GH_TOKEN"):
        e["GH_TOKEN"] = GH_TOKEN_FILE.read_text().strip()
        e["GITHUB_TOKEN"] = e["GH_TOKEN"]
    if DEEPSEEK_KEY_FILE.is_file() and not e.get("DEEPSEEK_API_KEY"):
        e["DEEPSEEK_API_KEY"] = DEEPSEEK_KEY_FILE.read_text().strip()
    return e


def run(cmd: list[str], *, cwd: Path | None = None, env_extra: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    e = env()
    if env_extra:
        e.update(env_extra)
    return subprocess.run(cmd, cwd=str(cwd) if cwd else None, env=e, text=True, capture_output=True)


def gh_api(task_repo: str, path: str, ref: str) -> str | None:
    url = f"repos/{task_repo}/contents/{path}?ref={ref}"
    p = run(["gh", "api", "-H", "Accept: application/vnd.github.raw", url])
    if p.returncode != 0:
        if "404" in (p.stderr + p.stdout):
            return None
        raise RuntimeError(f"gh api failed for {task_repo}:{path}: {p.stderr.strip()}")
    return p.stdout


def load_state() -> dict:
    if STATE_FILE.is_file():
        try:
            data = json.loads(STATE_FILE.read_text())
            if isinstance(data, dict):
                data.setdefault("tasks", {})
                return data
        except json.JSONDecodeError:
            pass
    return {"tasks": {}}


def save_state(state: dict) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n")
    tmp.replace(STATE_FILE)


def read_queue() -> list[dict]:
    raw = gh_api(REPO, QUEUE_PATH, BRANCH)
    if raw is None:
        return []
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"queue file is not valid JSON: {exc}") from exc
    tasks = data.get("tasks", []) if isinstance(data, dict) else data
    if not isinstance(tasks, list):
        raise RuntimeError("queue file must contain a list or an object with a 'tasks' list")
    return [t for t in tasks if isinstance(t, dict)]


def task_is_valid(task: dict) -> bool:
    return bool(
        task.get("id")
        and isinstance(task["id"], str)
        and TASK_ID_RE.match(task["id"])
        and task.get("repo")
        and isinstance(task["repo"], str)
        and REPO_RE.match(task["repo"])
        and task.get("task")
        and isinstance(task["task"], str)
    )


def task_prompt(task: dict) -> str:
    acceptance = str(task.get("acceptance") or "").strip()
    branch = str(task.get("branch") or BRANCH)
    return f"""You are the P0 autonomous worker on s-agents.

Task ID: {task['id']}
Target repository: {task['repo']}
Base branch: {branch}
Priority: {task.get('priority', 'P0')}

Task:
{task['task'].strip()}

Acceptance:
{acceptance or 'Run the relevant checks and report the concrete commands/output. Commit and push successful changes to the target branch.'}

Execution rules:
- Work in this repository checkout; you have full tool access for the task.
- Do not modify the queue file itself.
- Before editing files or pushing, briefly consider how the work could harm the operator or their privacy, secrets, data, machines, or services, and choose the least harmful, reversible path.
- P0 is async and push-first: commit and push each coherent change to GitHub/the target branch as soon as it exists; do NOT wait for full validation before pushing. Run validation afterwards; if validation fails, fix and push again. Never leave work only local.
- Push early and often; validation is asynchronous and follows the push, not the other way around.
- If the task cannot be completed, do not claim success; leave the repository in a clean, explainable state and report the blocker and exact evidence.
"""


def ensure_clean_repo(task_repo: str, dest: Path, branch: str) -> None:
    if dest.exists():
        shutil.rmtree(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    p = run(["gh", "repo", "clone", f"{REPO.split('/')[0]}/{task_repo}", str(dest), "--", "--depth", "1", "--branch", branch])
    if p.returncode != 0:
        # gh repo clone needs a real owner; REPO is owner/repo, so use the owner from the queue repo.
        owner = REPO.split("/", 1)[0]
        p = run(["gh", "repo", "clone", f"{owner}/{task_repo}", str(dest), "--", "--depth", "1", "--branch", branch])
    if p.returncode != 0:
        raise RuntimeError(f"clone {task_repo} failed: {p.stderr.strip() or p.stdout.strip()}")


def commit_and_push(dest: Path, task_id: str, branch: str, push: bool) -> str | None:
    p = run(["git", "status", "--porcelain"], cwd=dest)
    if p.returncode != 0:
        raise RuntimeError(f"git status failed: {p.stderr.strip()}")
    if p.stdout.strip():
        run(["git", "add", "-A"], cwd=dest)
        p = run(["git", "commit", "-m", f"agent-queue: {task_id}"], cwd=dest)
        if p.returncode != 0:
            raise RuntimeError(f"git commit failed: {p.stderr.strip() or p.stdout.strip()}")
    if push:
        p = run(["git", "push", "origin", f"HEAD:{branch}"], cwd=dest)
        if p.returncode != 0:
            raise RuntimeError(f"git push failed: {p.stderr.strip() or p.stdout.strip()}")
    p = run(["git", "rev-parse", "HEAD"], cwd=dest)
    return p.stdout.strip() if p.returncode == 0 else None


def run_task(task: dict, state: dict) -> None:
    task_id = task["id"]
    task_repo = task["repo"]
    branch = str(task.get("branch") or BRANCH)
    push = bool(task.get("push", True))
    started = now()
    job_dir = STATE_DIR / "jobs" / f"{task_id}-{int(time.time())}"
    job_dir.mkdir(parents=True, exist_ok=True)
    log_path = job_dir / "worker.log"
    repo_dir = job_dir / "repo"
    session_dir = STATE_DIR / "sessions"
    session_dir.mkdir(parents=True, exist_ok=True)

    state["tasks"][task_id] = {
        "status": "running",
        "started_at": started,
        "repo": task_repo,
        "job_dir": str(job_dir),
    }
    save_state(state)
    with log_path.open("a", encoding="utf-8") as log:
        log.write(f"[{now()}] starting task {task_id} repo {task_repo}\n")
        log.flush()
        try:
            ensure_clean_repo(task_repo, repo_dir, branch)
            msg = task_prompt(task)
            cmd = [
                PI,
                "--print",
                "--approve",
                "--provider",
                "deepseek",
                "--model",
                MODEL,
                "--session-dir",
                str(session_dir),
                "--",
                msg,
            ]
            task_env = env()
            task_env.update(
                {
                    "AGENT_QUEUE_TASK_ID": task_id,
                    "AGENT_QUEUE_TASK_PRIORITY": str(task.get("priority") or "P0"),
                    "AGENT_QUEUE_TASK_REPO": task_repo,
                }
            )
            proc = subprocess.Popen(
                cmd,
                cwd=str(repo_dir),
                env=task_env,
                stdout=log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
                text=True,
            )
            CURRENT_PID_FILE.write_text(f"{proc.pid}\n")
            try:
                rc = proc.wait(timeout=TIMEOUT_SECONDS)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGTERM)
                try:
                    rc = proc.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    rc = proc.wait()
                log.write(f"[{now()}] task timed out after {TIMEOUT_SECONDS}s\n")
            finally:
                CURRENT_PID_FILE.unlink(missing_ok=True)
            if rc != 0:
                raise RuntimeError(f"pi exited with status {rc}")
            commit = commit_and_push(repo_dir, task_id, branch, push)
            state["tasks"][task_id].update(
                {
                    "status": "done",
                    "finished_at": now(),
                    "exit_code": rc,
                    "commit": commit,
                }
            )
            log.write(f"[{now()}] task done commit={commit}\n")
        except Exception as exc:
            state["tasks"][task_id].update(
                {
                    "status": "failed",
                    "finished_at": now(),
                    "error": str(exc)[:1000],
                }
            )
            log.write(f"[{now()}] task failed: {exc}\n")
        finally:
            save_state(state)


def main() -> int:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with LOCK_FILE.open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("agent-queue: another instance is already running", file=sys.stderr)
            return 1
        state = load_state()
        # A crash leaves no worker process; do not silently claim a running task.
        for tid, entry in state.get("tasks", {}).items():
            if entry.get("status") == "running":
                entry["status"] = "failed"
                entry["error"] = "interrupted by worker restart"
                entry["finished_at"] = now()
        save_state(state)
        print(f"[{now()}] agent-queue started repo={REPO}/{QUEUE_PATH}@{BRANCH}", flush=True)
        while True:
            if PAUSE_FILE.exists():
                time.sleep(5)
                continue
            try:
                tasks = read_queue()
            except Exception as exc:
                print(f"[{now()}] queue read failed: {exc}", file=sys.stderr, flush=True)
                time.sleep(POLL_SECONDS)
                continue
            pending = None
            for task in tasks:
                if not task_is_valid(task):
                    continue
                tid = task["id"]
                if tid in state["tasks"]:
                    continue
                pending = task
                break
            if pending is None:
                time.sleep(POLL_SECONDS)
                continue
            run_task(pending, state)


if __name__ == "__main__":
    raise SystemExit(main())
