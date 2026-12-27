#!/usr/bin/env python3
"""Long-running P0 agent queue worker on s-agents.

Polls agent-queue/queue.json from the operator-owned internal Git service,
claims one task at a time, runs `pi --print` in a fresh clone of the target
repository, and records results in /persist/agent-queue/state.json.

Endpoint URL and PSK/token are read only from runtime secret files materialized
from SOPS. There is deliberately no public-GitHub fallback: if the internal
endpoint is missing, misconfigured, or unreachable the worker pauses (fail
closed) until the operator fixes it and resumes the queue.

This is deliberately a small serial worker, not a scheduler. The queue file is
operator-owned; tasks are immutable once started and are keyed by `id`.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import secrets as pysecrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from urllib import error as urlerror
from urllib import parse as urlparse
from urllib import request as urlrequest

STATE_DIR = Path(os.environ.get("AGENT_QUEUE_STATE_DIR", "/persist/agent-queue"))
REPO = os.environ.get("AGENT_QUEUE_REPO", "esp0xdeadbeef/nixos")
QUEUE_PATH = os.environ.get("AGENT_QUEUE_PATH", "agent-queue/queue.json")
BRANCH = os.environ.get("AGENT_QUEUE_BRANCH", "main")
POLL_SECONDS = int(os.environ.get("AGENT_QUEUE_POLL_SECONDS", "30"))
MODEL = os.environ.get("AGENT_QUEUE_MODEL", "deepseek-flash")
TIMEOUT_SECONDS = int(os.environ.get("AGENT_QUEUE_TIMEOUT_SECONDS", "3600"))
ENDPOINT_TIMEOUT_SECONDS = float(
    os.environ.get("AGENT_QUEUE_ENDPOINT_TIMEOUT_SECONDS", "10")
)
PI = os.environ.get("AGENT_QUEUE_PI", "pi")
HOME = Path(os.environ.get("HOME", "/home/deadbeef"))
DEEPSEEK_KEY_FILE = Path(
    os.environ.get(
        "AGENT_QUEUE_DEEPSEEK_KEY_FILE",
        str(HOME / ".config/sops-nix/secrets/deepseek-api"),
    )
)
GIT_URL_FILE = Path(
    os.environ.get("AGENT_QUEUE_GIT_URL_FILE", "/run/secrets/agent-git-endpoint")
)
GIT_PSK_FILE = Path(
    os.environ.get("AGENT_QUEUE_GIT_PSK_FILE", "/run/secrets/agent-git-psk")
)
GIT_PREVIOUS_PSK_FILE = Path(
    os.environ.get(
        "AGENT_QUEUE_GIT_PREVIOUS_PSK_FILE",
        "/run/secrets/agent-git-previous-psk",
    )
)
INTERNAL_GIT_PREFIX = "internal-git://"
PAUSE_FILE = STATE_DIR / "PAUSE"
STATE_FILE = STATE_DIR / "state.json"
CURRENT_PID_FILE = STATE_DIR / "current.pid"
LOCK_FILE = STATE_DIR / ".lock"
TASK_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")
URL_RE = re.compile(r"\b[A-Za-z][A-Za-z0-9+.-]*://[^\s'\"<>]+")
QUERY_RE = re.compile(r"\?[^\s'\"<>]+")

ASKPASS_SCRIPT = """#!/bin/sh
set -eu
case "$1" in
  *Username*) printf '%s\\n' "${AGENT_QUEUE_GIT_USER:-agent}" ;;
  *Password*) tr -d '\\r\\n' < "$AGENT_QUEUE_GIT_ASKPASS_PSK_FILE" ;;
  *) exit 1 ;;
esac
"""


class InternalGitError(RuntimeError):
    """Internal Git service is unavailable or misconfigured (fail closed)."""


@dataclass
class GitConfig:
    endpoint: str
    psk: str
    previous_psk: str
    psk_file: Path
    previous_psk_file: Path | None


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def sanitize_reason(text: str) -> str:
    """Remove URLs/query strings from any message that may be logged/audited."""
    cleaned = URL_RE.sub("<url>", str(text))
    cleaned = QUERY_RE.sub("", cleaned)
    return " ".join(cleaned.split())[:500]


def sanitize_output(text: str, cfg: GitConfig | None = None) -> str:
    if cfg is not None:
        if cfg.endpoint:
            text = text.replace(cfg.endpoint, "<internal-git-endpoint>")
            text = text.replace(cfg.endpoint.rstrip("/"), "<internal-git-endpoint>")
        if cfg.psk:
            text = text.replace(cfg.psk, "<redacted>")
        if cfg.previous_psk:
            text = text.replace(cfg.previous_psk, "<redacted>")
    return sanitize_reason(text)


def env() -> dict[str, str]:
    e = os.environ.copy()
    e.setdefault("HOME", str(HOME))
    e["PATH"] = (
        "/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:"
        + e.get("PATH", "/usr/bin:/bin")
    )
    e["PI_TELEMETRY"] = "0"
    e["PI_SKIP_VERSION_CHECK"] = "1"
    if DEEPSEEK_KEY_FILE.is_file() and not e.get("DEEPSEEK_API_KEY"):
        e["DEEPSEEK_API_KEY"] = DEEPSEEK_KEY_FILE.read_text().strip()
    return e


def run(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    env_extra: dict[str, str] | None = None,
) -> subprocess.CompletedProcess:
    e = env()
    if env_extra:
        e.update(env_extra)
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=e,
        text=True,
        capture_output=True,
    )


def read_secret_file(path: Path, label: str) -> str:
    try:
        value = path.read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        raise InternalGitError(f"internal git {label} secret file is missing") from None
    except OSError as exc:
        raise InternalGitError(
            f"internal git {label} secret file is unreadable ({exc.__class__.__name__})"
        ) from None
    if not value:
        raise InternalGitError(f"internal git {label} secret is empty")
    return value


def load_git_config() -> GitConfig:
    endpoint = read_secret_file(GIT_URL_FILE, "endpoint")
    psk = read_secret_file(GIT_PSK_FILE, "PSK")
    previous_psk = ""
    if GIT_PREVIOUS_PSK_FILE.is_file():
        try:
            previous_psk = GIT_PREVIOUS_PSK_FILE.read_text(encoding="utf-8").strip()
        except OSError as exc:
            raise InternalGitError(
                "internal git previous PSK secret file is unreadable "
                f"({exc.__class__.__name__})"
            ) from None

    parsed = urlparse.urlsplit(endpoint)
    if parsed.scheme not in ("http", "https", "file"):
        raise InternalGitError("internal git endpoint secret has an unsupported URL scheme")
    if parsed.username or parsed.password or parsed.query or parsed.fragment:
        raise InternalGitError(
            "internal git endpoint secret must not embed credentials, query strings, or fragments"
        )
    if parsed.scheme in ("http", "https") and not parsed.netloc:
        raise InternalGitError("internal git endpoint secret is missing a host")

    return GitConfig(
        endpoint=endpoint,
        psk=psk,
        previous_psk=previous_psk,
        psk_file=GIT_PSK_FILE,
        previous_psk_file=GIT_PREVIOUS_PSK_FILE if previous_psk else None,
    )


def describe_network_error(exc: BaseException) -> str:
    reason = getattr(exc, "reason", exc)
    if isinstance(reason, (TimeoutError, socket.timeout)):
        return "internal git endpoint unreachable (timed out)"
    if isinstance(reason, ConnectionRefusedError):
        return "internal git endpoint unreachable (connection refused)"
    if isinstance(reason, socket.gaierror):
        return "internal git endpoint unreachable (name resolution failed)"
    if isinstance(reason, OSError) and reason.strerror:
        return f"internal git endpoint unreachable ({reason.strerror})"
    return f"internal git endpoint unreachable ({type(exc).__name__})"


def split_repo(repo_name: str) -> tuple[str, str]:
    owner, sep, name = repo_name.partition("/")
    if not sep or not owner or not name or "/" in name:
        raise InternalGitError("AGENT_QUEUE_REPO must be owner/repo")
    return owner, name


def quote_path(path: str) -> str:
    return "/".join(urlparse.quote(part, safe="") for part in path.strip("/").split("/"))


class InternalGitClient:
    def __init__(self, cfg: GitConfig, timeout: float | None = None):
        self.cfg = cfg
        self.timeout = ENDPOINT_TIMEOUT_SECONDS if timeout is None else timeout

    def _candidate_psks(self) -> list[str]:
        candidates: list[str] = []
        for psk in (self.cfg.psk, self.cfg.previous_psk):
            if psk and psk not in candidates:
                candidates.append(psk)
        return candidates

    def get(self, path: str, query: dict[str, str] | None = None) -> bytes:
        parsed = urlparse.urlsplit(self.cfg.endpoint)
        if parsed.scheme not in ("http", "https"):
            raise InternalGitError("internal git endpoint is not an HTTP endpoint")
        url = self.cfg.endpoint.rstrip("/") + path
        if query:
            url += "?" + urlparse.urlencode(query)
        last_status: int | None = None
        for psk in self._candidate_psks():
            request = urlrequest.Request(
                url,
                headers={
                    "Authorization": f"token {psk}",
                    "Accept": "application/json, */*",
                    "User-Agent": "s-agents-agent-queue",
                },
            )
            try:
                with urlrequest.urlopen(request, timeout=self.timeout) as response:
                    return response.read()
            except urlerror.HTTPError as exc:
                last_status = exc.code
                if exc.code in (401, 403):
                    continue
                raise InternalGitError(
                    f"internal git endpoint returned HTTP {exc.code}"
                ) from None
            except (urlerror.URLError, TimeoutError, OSError) as exc:
                raise InternalGitError(describe_network_error(exc)) from None
        raise InternalGitError(
            f"internal git endpoint rejected authentication (HTTP {last_status or 401})"
        )


def queue_api_path() -> str:
    owner, repo_name = split_repo(REPO)
    return (
        f"/api/v1/repos/{urlparse.quote(owner, safe='')}/"
        f"{urlparse.quote(repo_name, safe='')}/raw/{quote_path(QUEUE_PATH)}"
    )


def read_queue(client: InternalGitClient | None = None) -> list[dict]:
    if client is None:
        client = InternalGitClient(load_git_config())
    raw = client.get(queue_api_path(), {"ref": BRANCH}).decode("utf-8")
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise RuntimeError("queue file is not valid JSON") from exc
    tasks = data.get("tasks", []) if isinstance(data, dict) else data
    if not isinstance(tasks, list):
        raise RuntimeError(
            "queue file must contain a list or an object with a 'tasks' list"
        )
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
- P0 is async and push-first: commit and push each coherent change to the internal Git service/target branch as soon as it exists; do NOT wait for full validation before pushing. Run validation afterwards; if validation fails, fix and push again. Never leave work only local.
- Push early and often; validation is asynchronous and follows the push, not the other way around.
- If the task cannot be completed, do not claim success; leave the repository in a clean, explainable state and report the blocker and exact evidence.
"""


def write_askpass(directory: Path) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / "git-askpass.sh"
    path.write_text(ASKPASS_SCRIPT, encoding="utf-8")
    path.chmod(0o700)
    return path


def git_env(cfg: GitConfig, askpass: Path, psk_file: Path) -> dict[str, str]:
    base = cfg.endpoint if cfg.endpoint.endswith("/") else cfg.endpoint + "/"
    return {
        "GIT_ASKPASS": str(askpass),
        "GIT_TERMINAL_PROMPT": "0",
        "AGENT_QUEUE_GIT_ASKPASS_PSK_FILE": str(psk_file),
        "AGENT_QUEUE_GIT_USER": REPO.partition("/")[0] or "agent",
        "GIT_CONFIG_COUNT": "1",
        "GIT_CONFIG_KEY_0": f"url.{base}.insteadOf",
        "GIT_CONFIG_VALUE_0": INTERNAL_GIT_PREFIX,
    }


def run_git(
    args: list[str],
    *,
    cwd: Path | None,
    cfg: GitConfig,
    askpass: Path,
    psk_file: Path,
) -> subprocess.CompletedProcess:
    e = env()
    e.update(git_env(cfg, askpass, psk_file))
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd) if cwd else None,
        env=e,
        text=True,
        capture_output=True,
    )


def git_failure_detail(proc: subprocess.CompletedProcess, cfg: GitConfig) -> str:
    return sanitize_output((proc.stderr or "") + (proc.stdout or ""), cfg)


def psk_attempts(cfg: GitConfig) -> list[Path]:
    attempts = [cfg.psk_file]
    if cfg.previous_psk and cfg.previous_psk_file and cfg.previous_psk_file != cfg.psk_file:
        attempts.append(cfg.previous_psk_file)
    return attempts


def ensure_clean_repo(
    task_repo: str,
    dest: Path,
    branch: str,
    cfg: GitConfig,
    askpass: Path,
) -> None:
    if dest.exists():
        shutil.rmtree(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    owner, _ = split_repo(REPO)
    placeholder = f"{INTERNAL_GIT_PREFIX}{owner}/{task_repo}.git"
    last: subprocess.CompletedProcess | None = None
    for psk_file in psk_attempts(cfg):
        p = run_git(
            ["clone", "--depth", "1", "--branch", branch, placeholder, str(dest)],
            cwd=dest.parent,
            cfg=cfg,
            askpass=askpass,
            psk_file=psk_file,
        )
        if p.returncode == 0:
            return
        last = p
        if dest.exists():
            shutil.rmtree(dest, ignore_errors=True)
    detail = git_failure_detail(last, cfg) if last is not None else "no attempt"
    raise InternalGitError(f"internal git clone failed: {detail or 'unknown error'}")


def commit_and_push(
    dest: Path,
    task_id: str,
    branch: str,
    push: bool,
    cfg: GitConfig,
    askpass: Path,
) -> str | None:
    p = run_git(
        ["status", "--porcelain"],
        cwd=dest,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    if p.returncode != 0:
        raise RuntimeError(
            f"git status failed: {git_failure_detail(p, cfg) or 'unknown error'}"
        )
    if p.stdout.strip():
        run_git(
            ["add", "-A"],
            cwd=dest,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        p = run_git(
            ["commit", "-m", f"agent-queue: {task_id}"],
            cwd=dest,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        if p.returncode != 0:
            raise RuntimeError(
                f"git commit failed: {git_failure_detail(p, cfg) or 'unknown error'}"
            )
    if push:
        last: subprocess.CompletedProcess | None = None
        for psk_file in psk_attempts(cfg):
            p = run_git(
                ["push", "origin", f"HEAD:{branch}"],
                cwd=dest,
                cfg=cfg,
                askpass=askpass,
                psk_file=psk_file,
            )
            if p.returncode == 0:
                break
            last = p
        else:
            detail = git_failure_detail(last, cfg) if last is not None else "no attempt"
            raise InternalGitError(
                f"internal git push failed: {detail or 'unknown error'}"
            )
    p = run_git(
        ["rev-parse", "HEAD"],
        cwd=dest,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    return p.stdout.strip() if p.returncode == 0 else None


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


def pause_for_endpoint(reason: str, state: dict) -> None:
    reason = sanitize_reason(reason) or "internal git endpoint unavailable"
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    tmp = PAUSE_FILE.with_suffix(".tmp")
    tmp.write_text(reason + "\n", encoding="utf-8")
    tmp.replace(PAUSE_FILE)
    state["endpoint"] = {"status": "blocked", "reason": reason, "at": now()}
    save_state(state)


def poll_queue(state: dict) -> list[dict] | None:
    try:
        return read_queue()
    except InternalGitError as exc:
        reason = sanitize_reason(str(exc))
        print(
            f"[{now()}] internal git endpoint fail-closed: {reason}",
            file=sys.stderr,
            flush=True,
        )
        pause_for_endpoint(reason, state)
        return None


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
            cfg = load_git_config()
            askpass = write_askpass(job_dir)
            ensure_clean_repo(task_repo, repo_dir, branch, cfg, askpass)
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
            task_env.update(git_env(cfg, askpass, cfg.psk_file))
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
            commit = commit_and_push(repo_dir, task_id, branch, push, cfg, askpass)
            state["tasks"][task_id].update(
                {
                    "status": "done",
                    "finished_at": now(),
                    "exit_code": rc,
                    "commit": commit,
                }
            )
            log.write(f"[{now()}] task done commit={commit}\n")
        except InternalGitError as exc:
            reason = sanitize_reason(str(exc))
            state["tasks"].pop(task_id, None)
            log.write(f"[{now()}] internal git endpoint fail-closed: {reason}\n")
            pause_for_endpoint(reason, state)
        except Exception as exc:
            reason = sanitize_reason(str(exc))
            state["tasks"][task_id].update(
                {
                    "status": "failed",
                    "finished_at": now(),
                    "error": reason[:1000],
                }
            )
            log.write(f"[{now()}] task failed: {reason}\n")
        finally:
            save_state(state)


def selftest() -> int:
    import http.server
    import threading

    global STATE_DIR, PAUSE_FILE, STATE_FILE, CURRENT_PID_FILE, LOCK_FILE
    global REPO, QUEUE_PATH, BRANCH, GIT_URL_FILE, GIT_PSK_FILE, GIT_PREVIOUS_PSK_FILE
    global ENDPOINT_TIMEOUT_SECONDS

    saved = {
        "STATE_DIR": STATE_DIR,
        "PAUSE_FILE": PAUSE_FILE,
        "STATE_FILE": STATE_FILE,
        "CURRENT_PID_FILE": CURRENT_PID_FILE,
        "LOCK_FILE": LOCK_FILE,
        "REPO": REPO,
        "QUEUE_PATH": QUEUE_PATH,
        "BRANCH": BRANCH,
        "GIT_URL_FILE": GIT_URL_FILE,
        "GIT_PSK_FILE": GIT_PSK_FILE,
        "GIT_PREVIOUS_PSK_FILE": GIT_PREVIOUS_PSK_FILE,
        "ENDPOINT_TIMEOUT_SECONDS": ENDPOINT_TIMEOUT_SECONDS,
    }
    git_env_keys = [
        "GIT_AUTHOR_NAME",
        "GIT_AUTHOR_EMAIL",
        "GIT_COMMITTER_NAME",
        "GIT_COMMITTER_EMAIL",
    ]
    saved_git_env = {key: os.environ.get(key) for key in git_env_keys}
    work = Path(tempfile.mkdtemp(prefix="agent-queue-selftest-"))
    server = None
    try:
        os.environ["GIT_AUTHOR_NAME"] = "agent-queue-selftest"
        os.environ["GIT_AUTHOR_EMAIL"] = "selftest@127.0.0.1"
        os.environ["GIT_COMMITTER_NAME"] = "agent-queue-selftest"
        os.environ["GIT_COMMITTER_EMAIL"] = "selftest@127.0.0.1"
        os.environ["GIT_CONFIG_GLOBAL"] = "/dev/null"
        os.environ["GIT_CONFIG_SYSTEM"] = "/dev/null"

        STATE_DIR = work / "state"
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        PAUSE_FILE = STATE_DIR / "PAUSE"
        STATE_FILE = STATE_DIR / "state.json"
        CURRENT_PID_FILE = STATE_DIR / "current.pid"
        LOCK_FILE = STATE_DIR / ".lock"
        REPO = "owner/nixos"
        QUEUE_PATH = "agent-queue/queue.json"
        BRANCH = "main"
        ENDPOINT_TIMEOUT_SECONDS = 5.0

        # Local temporary bare repository: clone and push through the
        # internal-git placeholder without putting the endpoint in git config.
        remotes = work / "remotes"
        bare = remotes / "owner" / "nixos.git"
        bare.parent.mkdir(parents=True)
        bare_env = env()
        subprocess.run(
            ["git", "init", "--bare", "-q", "-b", "main", str(bare)],
            env=bare_env,
            check=True,
        )
        seed = work / "seed"
        subprocess.run(
            ["git", "clone", "-q", str(bare), str(seed)],
            env=bare_env,
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        (seed / "README.md").write_text("v1\n", encoding="utf-8")
        subprocess.run(
            ["git", "-C", str(seed), "add", "-A"], env=bare_env, check=True
        )
        subprocess.run(
            ["git", "-C", str(seed), "commit", "-q", "-m", "v1"],
            env=bare_env,
            check=True,
        )
        subprocess.run(
            ["git", "-C", str(seed), "branch", "-M", "main"],
            env=bare_env,
            check=True,
        )
        subprocess.run(
            ["git", "-C", str(seed), "push", "-q", "-u", "origin", "main"],
            env=bare_env,
            check=True,
        )
        subprocess.run(
            ["git", "-C", str(bare), "symbolic-ref", "HEAD", "refs/heads/main"],
            env=bare_env,
            check=True,
        )

        GIT_URL_FILE = work / "endpoint"
        GIT_PSK_FILE = work / "psk"
        GIT_PREVIOUS_PSK_FILE = work / "previous-psk"
        active_psk = pysecrets.token_urlsafe(32)
        previous_psk = pysecrets.token_urlsafe(32)
        GIT_URL_FILE.write_text(remotes.as_uri() + "\n", encoding="utf-8")
        GIT_PSK_FILE.write_text(active_psk + "\n", encoding="utf-8")
        GIT_PREVIOUS_PSK_FILE.write_text(previous_psk + "\n", encoding="utf-8")

        cfg = load_git_config()
        askpass = write_askpass(work / "job")
        clone = work / "clone"
        ensure_clean_repo("nixos", clone, "main", cfg, askpass)
        assert (clone / "README.md").read_text(encoding="utf-8") == "v1\n"
        clone_remote = (clone / ".git" / "config").read_text(encoding="utf-8")
        assert remotes.as_uri() not in clone_remote, "endpoint URL leaked into git remote"
        (clone / "changed.txt").write_text("changed\n", encoding="utf-8")
        commit_and_push(clone, "selftest-task", "main", True, cfg, askpass)
        subject = subprocess.run(
            ["git", "--git-dir", str(bare), "log", "-1", "--pretty=%s"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()
        assert subject == "agent-queue: selftest-task", "push did not reach bare repo"

        # Mock HTTP queue endpoint on loopback; verify auth header and old/new
        # PSK grace fallback, and that auth never appears in the query string.
        queue_payload = json.dumps(
            {"tasks": [{"id": "selftest", "repo": "nixos", "task": "noop"}]}
        ).encode()
        http_state: dict = {"accepted": {active_psk}, "paths": []}

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                http_state["paths"].append(self.path)
                auth = self.headers.get("Authorization", "")
                if auth not in {f"token {value}" for value in http_state["accepted"]}:
                    body = b"unauthorized"
                    code = 401
                elif self.path.split("?", 1)[0] == (
                    "/api/v1/repos/owner/nixos/raw/agent-queue/queue.json"
                ):
                    body = queue_payload
                    code = 200
                else:
                    body = b"not found"
                    code = 404
                self.send_response(code)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args: object) -> None:
                return

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        port = server.server_address[1]
        GIT_URL_FILE.write_text(f"http://127.0.0.1:{port}\n", encoding="utf-8")
        GIT_PSK_FILE.write_text(active_psk + "\n", encoding="utf-8")
        GIT_PREVIOUS_PSK_FILE.write_text(previous_psk + "\n", encoding="utf-8")
        tasks = read_queue()
        assert len(tasks) == 1 and tasks[0]["id"] == "selftest"
        assert not any(
            "token" in path or "psk" in path or active_psk in path
            for path in http_state["paths"]
        ), "credential leaked into request query string"

        http_state["accepted"] = {previous_psk}
        tasks = read_queue()
        assert len(tasks) == 1 and tasks[0]["id"] == "selftest"

        # Unreachable configured internal endpoint must fail closed and pause.
        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        closed_port = sock.getsockname()[1]
        sock.close()
        GIT_URL_FILE.write_text(
            f"http://127.0.0.1:{closed_port}\n", encoding="utf-8"
        )
        PAUSE_FILE.unlink(missing_ok=True)
        state: dict = {"tasks": {}}
        result = poll_queue(state)
        assert result is None, "unreachable endpoint should fail closed"
        assert PAUSE_FILE.exists(), "unreachable endpoint should create PAUSE"
        assert state["endpoint"]["status"] == "blocked"
        recorded = PAUSE_FILE.read_text(encoding="utf-8") + json.dumps(state)
        assert "127.0.0.1" not in recorded, "endpoint URL leaked into pause/state"
        assert active_psk not in recorded and previous_psk not in recorded, (
            "PSK leaked into pause/state"
        )

        print(
            "agent-queue self-test passed: mock queue, old/new PSK grace, "
            "local bare git, unreachable fail-closed"
        )
        return 0
    except Exception as exc:
        print(
            f"agent-queue self-test FAILED: {sanitize_reason(str(exc))}",
            file=sys.stderr,
        )
        return 1
    finally:
        if server is not None:
            server.shutdown()
            server.server_close()
        for key, value in saved.items():
            globals()[key] = value
        for key, value in saved_git_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        shutil.rmtree(work, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--selftest", action="store_true", help="run hermetic self-test")
    parser.add_argument(
        "--check-endpoint",
        action="store_true",
        help="read the configured internal endpoint once and exit",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=ENDPOINT_TIMEOUT_SECONDS,
        help="endpoint timeout in seconds for --check-endpoint",
    )
    args = parser.parse_args(argv)
    if args.selftest:
        return selftest()
    if args.check_endpoint:
        try:
            client = InternalGitClient(load_git_config(), timeout=args.timeout)
            tasks = read_queue(client)
        except InternalGitError as exc:
            print(
                f"internal git endpoint check blocked: {sanitize_reason(str(exc))}",
                file=sys.stderr,
            )
            return 2
        except Exception as exc:
            print(
                f"internal git endpoint check blocked: {sanitize_reason(str(exc))}",
                file=sys.stderr,
            )
            return 2
        print(f"internal git endpoint check ok: queue tasks={len(tasks)}")
        return 0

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
        print(
            f"[{now()}] agent-queue started internal-repo={REPO}/{QUEUE_PATH}@{BRANCH}",
            flush=True,
        )
        while True:
            if PAUSE_FILE.exists():
                time.sleep(5)
                continue
            tasks = poll_queue(state)
            if tasks is None:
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
