#!/usr/bin/env python3
"""Queue-grabber PXXX agent worker on s-agents.

Polls the operator-owned internal Git queues, grabs items into parallel task
workers, and for each item:

1. translates/segments it with the adaptive thinking ladder (default
   `off,off,off,low,low,high,max`, so every agent starts at off/none);
2. puts the segments on a shared work queue grabbed by concurrent executor
   agents in isolated worktrees; the planner may choose a lower/off thinking
   level per segment, clamped to its own current level;
3. checks changed .py files for Python parse/compile errors; on a parse error
   it opens the explicit, audited parse-selfcheck ESCAPE HATCH: spawns a
   `deepseek-flash` high-thinking self-check agent that may only touch the
   broken files, commits `fix(parse-selfcheck): ...`, and records
   `parse-selfcheck.json`; the pre-commit hook rejects syntax-broken Python so
   this hatch is not a normal shortcut;
4. runs the post-check over the integrated diff at the current ladder level;
5. runs the pre-prod validation agent before every policy-checked push (all
   priority bands, regardless of postcheck.needs_validation, also on the
   adaptive ladder), after the task's exact `acceptance_commands` and any
   `bash run-all-tests.sh` (when present) pass; any nonzero result fails
   closed (no push, no queue consumption);
6. retries the whole translate/segment/post-check/validation attempt on
   failure at the same/lower level first, escalates only after repeated
   failures, and reaches `max` last, where the max planner re-segments the
   complex item over low/off subagents; then pushes once under the global push
   gate and verifies the remote before marking the task done in
   /persist/agent-queue/state.json.

Segment agents still use `pi --mode rpc` with `/goal @<segment-goal> @<context>`
(the mandatory P0 docs snapshot is inlined as context); one-shot translator,
post-check and validation calls use non-interactive `pi --print`. The queue
never uses deepseek-v4-pro.

Endpoint URL and PSK/token are read only from runtime secret files materialized
from SOPS. While the internal Git endpoint is unset or empty, the worker falls
back to GitHub using the existing gh-token secret so pending tasks are still
picked up. Endpoint/network errors are logged and retried; only an explicit
operator `agentctl pause` creates /run/agent-queue/PAUSE (runtime tmpfs,
cleared on reboot).
"""

from __future__ import annotations

import argparse
import atexit
import concurrent.futures
import errno
import fcntl
import fnmatch
import hashlib
import json
import math
import os
import queue as pyqueue
import re
import secrets as pysecrets
import select
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from urllib import error as urlerror
from urllib import parse as urlparse
from urllib import request as urlrequest

STATE_DIR = Path(os.environ.get("AGENT_QUEUE_STATE_DIR", "/persist/agent-queue"))
REPO = os.environ.get("AGENT_QUEUE_REPO", "esp0xdeadbeef/nixos")
QUEUE_PATH = os.environ.get("AGENT_QUEUE_PATH", "agent-queue/queue.json")
BRANCH = os.environ.get("AGENT_QUEUE_BRANCH", "main")
TESTING_BRANCH = os.environ.get("AGENT_QUEUE_TESTING_BRANCH", "testing")
TESTING_QUEUE_PATH = os.environ.get(
    "AGENT_QUEUE_TESTING_QUEUE_PATH", "agent-queue/testing-queue.json"
)
TESTING_VM_NAME = os.environ.get("AGENT_QUEUE_TESTING_VM", "s-testing-lowprio")
POLL_SECONDS = int(os.environ.get("AGENT_QUEUE_POLL_SECONDS", "30"))
FAILED_RETRY_SECONDS = int(os.environ.get("AGENT_QUEUE_FAILED_RETRY_SECONDS", "300"))
MODEL = os.environ.get("AGENT_QUEUE_MODEL", "deepseek-flash")
THINKING_LEVEL_RANK = {
    "off": 0,
    "minimal": 1,
    "low": 2,
    "medium": 3,
    "high": 4,
    "xhigh": 5,
    "max": 6,
}


def normalize_thinking_level(value: object, default: str = "off") -> str:
    level = str(value or "").strip().lower()
    if level == "none":
        level = "off"
    return level if level in THINKING_LEVEL_RANK else default


def parse_thinking_ladder(raw: object) -> list[str]:
    if isinstance(raw, (list, tuple)):
        items = [str(item) for item in raw]
    else:
        items = str(raw or "").split(",")
    levels = [normalize_thinking_level(item, "") for item in items if str(item).strip()]
    levels = [level for level in levels if level]
    return levels or ["off", "off", "off", "low", "low", "high", "max"]


def clamp_thinking_level(requested: object, ceiling: object) -> str:
    req = normalize_thinking_level(requested, "off")
    cap = normalize_thinking_level(ceiling, "off")
    return req if THINKING_LEVEL_RANK[req] <= THINKING_LEVEL_RANK[cap] else cap


def single_segment(task: dict, goal_text: str) -> list[dict]:
    """One segment covering the whole item: no extra splitting overhead."""
    task_text, acceptance = validate_goal_task(task)
    return [
        {
            "id": "s1",
            "instruction": task_text,
            "acceptance": acceptance,
            "thinking": "off",
            "depends_on": [],
        }
    ]


# Start every agent at off/none and escalate only after repeated failures; max
# is the last resort and can re-segment the work over lower-level subagents.
THINKING_LADDER = parse_thinking_ladder(
    os.environ.get("AGENT_QUEUE_THINKING_LADDER", "off,off,off,low,low,high,max")
)
TASK_WORKERS = max(1, int(os.environ.get("AGENT_QUEUE_TASK_WORKERS", "4")))
SEGMENT_WORKERS = max(1, int(os.environ.get("AGENT_QUEUE_SEGMENT_WORKERS", "24")))
MAX_SEGMENTS = max(1, int(os.environ.get("AGENT_QUEUE_MAX_SEGMENTS", "12")))
# The goal extension allows up to 24 h per goal. Give the RPC process a small
# grace beyond that cap instead of killing a live goal loop after one hour.
GOAL_LOOP_MAX_SECONDS = 24 * 60 * 60
GOAL_TIMEOUT_GRACE_SECONDS = 600
TIMEOUT_SECONDS = float(
    os.environ.get(
        "AGENT_QUEUE_TIMEOUT_SECONDS",
        str(GOAL_LOOP_MAX_SECONDS + GOAL_TIMEOUT_GRACE_SECONDS),
    )
)
# A segment may use the full task timeout by default; an explicit
# AGENT_QUEUE_SEGMENT_TIMEOUT_SECONDS only lowers that cap.
SEGMENT_TIMEOUT_SECONDS = float(
    os.environ.get("AGENT_QUEUE_SEGMENT_TIMEOUT_SECONDS", str(TIMEOUT_SECONDS))
)
ONE_SHOT_TIMEOUT_SECONDS = float(
    os.environ.get("AGENT_QUEUE_ONE_SHOT_TIMEOUT_SECONDS", "1800")
)
CHECK_COMMAND_TIMEOUT_SECONDS = float(
    os.environ.get("AGENT_QUEUE_CHECK_TIMEOUT_SECONDS", "300")
)
NIX_CHECK_TIMEOUT_SECONDS = float(
    os.environ.get("AGENT_QUEUE_NIX_CHECK_TIMEOUT_SECONDS", "600")
)
ENDPOINT_TIMEOUT_SECONDS = float(
    os.environ.get("AGENT_QUEUE_ENDPOINT_TIMEOUT_SECONDS", "10")
)
GIT_COMMAND_TIMEOUT_SECONDS = float(
    os.environ.get("AGENT_QUEUE_GIT_TIMEOUT_SECONDS", "180")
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
GH_TOKEN_FILE = Path(
    os.environ.get("AGENT_QUEUE_GH_TOKEN_FILE", "/run/secrets/gh-token")
)
INTERNAL_GIT_PREFIX = "internal-git://"
PAUSE_FILE = Path(
    os.environ.get("AGENT_QUEUE_PAUSE_FILE", "/run/agent-queue/PAUSE")
)
STATE_FILE = STATE_DIR / "state.json"
CURRENT_PID_FILE = STATE_DIR / "current.pid"
LOCK_FILE = STATE_DIR / ".lock"
GOALS_DIR = Path(os.environ.get("AGENT_QUEUE_GOALS_DIR", str(STATE_DIR / "goals")))
TASK_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,120}$")
PRIORITY_RE = re.compile(r"^[Pp](\d{3})$")
EMAIL_RE = re.compile(r"[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
LONG_TOKEN_RE = re.compile(r"\b[A-Za-z0-9+/=_-]{32,}\b")
BAND_P000 = "P000-P099"
BAND_P100 = "P100-P199"
BAND_P200 = "P200-P999"
MAIN_BRANCH = "main"
MIN_GOAL_COMPACT_CHARS = 20
GOAL_PROMPT_ID = "goal-prompt-1"
STATE_LOCK = threading.RLock()
ACTIVE_LOCK = threading.Lock()
ACTIVE_TASKS: set[str] = set()
# One shared gate for every remote queue-consume and branch push, so task
# consumption and final pushes can never race on the queue branches.
GIT_REMOTE_LOCK = threading.Lock()
GITHUB_QUEUE_READ_LOCK = threading.Lock()
# Mandatory P0 operating docs copied from the fresh job checkout every run.
# AGENTS.md is already loaded by pi as project context (system prompt section
# project_context), so it is not duplicated here. Keep this list in sync with
# agent-queue/README.md.
P0_MANDATORY_DOCS = (
    "docs/p0xx-breakglass.md",
    "docs/agent-watchers.md",
    "agent-queue/README.md",
)
REPO_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")
GLOB_PART_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")
GITHUB_API_URL = os.environ.get("AGENT_QUEUE_GITHUB_API_URL", "https://api.github.com")
# Private queue repos may not be visible to the limited GitHub API token;
# read the queue over the s-agents GitHub SSH identity when enabled.
GITHUB_QUEUE_GIT_FALLBACK = (
    os.environ.get("AGENT_QUEUE_GITHUB_QUEUE_GIT", "0") == "1"
)
URL_RE = re.compile(r"\b[A-Za-z][A-Za-z0-9+.-]*://[^\s'\"<>]+")
QUERY_RE = re.compile(r"\?[^\s'\"<>]+")
HOST_PATH_RE = re.compile(
    r"^nixos/(?:virtual-machine/nixos-shell-vm|server|laptop)/([^/]+)/"
)
HOST_CANDIDATE_RE = re.compile(r"(?<![A-Za-z0-9_])([sl]-[a-z0-9][a-z0-9-]*)")
UNIT_SCRIPT_DRV_RE = re.compile(
    r"unit-script-([A-Za-z0-9@_.-]+?)-start(?:\.drv)?\b"
)
UNIT_SERVICE_DRV_RE = re.compile(
    r"(?<![A-Za-z0-9_-])unit-([A-Za-z0-9@_.-]+)\.service(?:\.drv)?\b"
)
SERVICE_NAME_RE = re.compile(
    r'systemd\.services\.(?:"([^"]+)"|([A-Za-z0-9_-]+))\s*='
)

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


class GoalRejected(ValueError):
    """Task goal text is empty or too trivial to execute."""


class GoalRPCError(RuntimeError):
    """The RPC goal run failed or did not produce a verified escape."""


class DeterministicCheckError(GoalRPCError):
    """A deterministic post-change check still failed after repair."""


class GoalTimeoutError(RuntimeError):
    """The RPC goal run exceeded the worker timeout."""


class MandatoryDocsError(RuntimeError):
    """A mandatory P0 operating doc is missing or unusable in the checkout."""


class PushPolicyError(ValueError):
    """Task priority/branch violates the protected-main push policy."""


@dataclass
class GitConfig:
    endpoint: str
    psk: str
    previous_psk: str
    psk_file: Path
    previous_psk_file: Path | None
    github: bool = False


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def write_current_pid() -> None:
    """Publish the worker PID for agentctl status/kill."""
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    tmp = CURRENT_PID_FILE.with_name(
        f".{CURRENT_PID_FILE.name}.{os.getpid()}.tmp"
    )
    tmp.write_text(f"{os.getpid()}\n", encoding="utf-8")
    tmp.replace(CURRENT_PID_FILE)


def clear_current_pid() -> None:
    """Remove current.pid only when it still belongs to this process."""
    try:
        if CURRENT_PID_FILE.read_text(encoding="utf-8").strip() == str(os.getpid()):
            CURRENT_PID_FILE.unlink()
    except (FileNotFoundError, OSError):
        pass


def sanitize_reason(text: str) -> str:
    """Remove URLs/query strings from any message that may be logged/audited."""
    cleaned = URL_RE.sub("<url>", str(text))
    cleaned = QUERY_RE.sub("", cleaned)
    return " ".join(cleaned.split())[:500]


def sanitize_event_value(value: object, limit: int = 160) -> str:
    """Event metadata must never carry URLs, addresses or token-like values."""
    cleaned = sanitize_reason(str(value))
    cleaned = EMAIL_RE.sub("<redacted>", cleaned)
    cleaned = LONG_TOKEN_RE.sub("<redacted>", cleaned)
    return cleaned[:limit]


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


def sanitize_traceback(text: str, cfg: GitConfig | None = None) -> str:
    """Keep a readable multi-line traceback while redacting URLs/credentials."""
    if cfg is not None:
        if cfg.endpoint:
            text = text.replace(cfg.endpoint, "<internal-git-endpoint>")
            text = text.replace(cfg.endpoint.rstrip("/"), "<internal-git-endpoint>")
        if cfg.psk:
            text = text.replace(cfg.psk, "<redacted>")
        if cfg.previous_psk:
            text = text.replace(cfg.previous_psk, "<redacted>")
    lines = []
    for line in str(text).splitlines():
        line = URL_RE.sub("<url>", line)
        line = QUERY_RE.sub("", line)
        lines.append(line[:1000])
    return "\n".join(lines)[:16000]


def env() -> dict[str, str]:
    e = os.environ.copy()
    e.setdefault("HOME", str(HOME))
    e["PATH"] = (
        "/run/current-system/sw/bin:/home/deadbeef/.nix-profile/bin:"
        + e.get("PATH", "/usr/bin:/bin")
    )
    e["PI_TELEMETRY"] = "0"
    e["PI_SKIP_VERSION_CHECK"] = "1"
    # Keep Python bytecode out of the repo/store checkouts; write to /dev/shm.
    e.setdefault("PYTHONPYCACHEPREFIX", "/dev/shm")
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


def load_github_fallback_config() -> GitConfig:
    token = read_secret_file(GH_TOKEN_FILE, "GitHub token")
    return GitConfig(
        endpoint="ssh://git@github.com/",
        psk=token,
        previous_psk="",
        psk_file=GH_TOKEN_FILE,
        previous_psk_file=None,
        github=True,
    )


def load_git_config() -> GitConfig:
    try:
        endpoint = read_secret_file(GIT_URL_FILE, "endpoint")
    except InternalGitError as exc:
        if "secret file is missing" not in str(exc) and "secret is empty" not in str(exc):
            raise
        endpoint = ""
    if not endpoint:
        return load_github_fallback_config()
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


def queue_api_path(path: str = QUEUE_PATH) -> str:
    owner, repo_name = split_repo(REPO)
    return (
        f"/api/v1/repos/{urlparse.quote(owner, safe='')}/"
        f"{urlparse.quote(repo_name, safe='')}/raw/{quote_path(path)}"
    )


def github_git_read_queue(
    cfg: GitConfig, path: str = QUEUE_PATH, branch: str = BRANCH
) -> bytes:
    """Read a queue file over GitHub SSH when the API token cannot see the repo.

    The s-agents GitHub SSH identity can reach the private queue repositories;
    the restricted API token cannot.  A small bare cache under runtime state
    keeps polling cheap and never stores credentials in git.
    """
    owner, repo_name = split_repo(REPO)
    url = f"ssh://git@github.com/{owner}/{repo_name}.git"
    cache = STATE_DIR / "github-queue-cache" / f"{owner}-{repo_name}.git"
    with GITHUB_QUEUE_READ_LOCK:
        try:
            cache.parent.mkdir(parents=True, exist_ok=True)
            git_env = env()
            git_env["GIT_TERMINAL_PROMPT"] = "0"
            git_env["GIT_SSH_COMMAND"] = (
                "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
            )

            def run_git_bytes(args: list[str]) -> subprocess.CompletedProcess[bytes]:
                return subprocess.run(
                    ["git", *args],
                    env=git_env,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    timeout=GIT_COMMAND_TIMEOUT_SECONDS,
                )

            if not (cache / "HEAD").is_file():
                init = run_git_bytes(["init", "--bare", "--quiet", str(cache)])
                if init.returncode != 0:
                    raise InternalGitError("GitHub queue cache init failed")
            fetch = run_git_bytes(
                [
                    "--git-dir",
                    str(cache),
                    "fetch",
                    "--quiet",
                    "--depth=1",
                    "--force",
                    url,
                    f"refs/heads/{branch}",
                ]
            )
            if fetch.returncode != 0:
                detail = sanitize_output(
                    (fetch.stderr or b"").decode("utf-8", "replace")
                    + (fetch.stdout or b"").decode("utf-8", "replace"),
                    cfg,
                )
                low = detail.lower()
                if any(
                    marker in low
                    for marker in (
                        "couldn't find remote ref",
                        "not found",
                        "does not exist",
                        "no such remote ref",
                    )
                ):
                    raise InternalGitError("GitHub queue branch not found")
                raise InternalGitError(
                    f"github queue fetch failed: {detail[:200] or 'unknown error'}"
                )
            show = run_git_bytes(
                ["--git-dir", str(cache), "show", f"FETCH_HEAD:{path}"]
            )
            if show.returncode != 0:
                raise InternalGitError("GitHub queue file not found")
            return show.stdout
        except subprocess.TimeoutExpired:
            raise InternalGitError("GitHub queue git read timed out") from None


def github_read_queue(cfg: GitConfig, path: str = QUEUE_PATH, branch: str = BRANCH) -> bytes:
    if GITHUB_QUEUE_GIT_FALLBACK:
        return github_git_read_queue(cfg, path, branch)
    owner, repo_name = split_repo(REPO)
    url = (
        f"https://api.github.com/repos/{urlparse.quote(owner, safe='')}/"
        f"{urlparse.quote(repo_name, safe='')}/contents/"
        f"{quote_path(path)}?ref={urlparse.quote(branch, safe='')}"
    )
    request = urlrequest.Request(
        url,
        headers={
            "Authorization": f"Bearer {cfg.psk}",
            "Accept": "application/vnd.github.raw",
            "User-Agent": "s-agents-agent-queue",
        },
    )
    try:
        with urlrequest.urlopen(request, timeout=ENDPOINT_TIMEOUT_SECONDS) as response:
            return response.read()
    except urlerror.HTTPError as exc:
        if exc.code == 404:
            return b'{"tasks": []}'
        raise InternalGitError(
            f"GitHub queue endpoint returned HTTP {exc.code}"
        ) from None
    except (urlerror.URLError, TimeoutError, OSError) as exc:
        raise InternalGitError("GitHub queue endpoint unreachable") from None


def read_queue(
    client: InternalGitClient | None = None,
    cfg: GitConfig | None = None,
    *,
    path: str | None = None,
    branch: str | None = None,
) -> list[dict]:
    path = path or QUEUE_PATH
    branch = branch or BRANCH
    if cfg is None:
        cfg = load_git_config()
    if client is None:
        if cfg.github:
            raw = github_read_queue(cfg, path, branch).decode("utf-8")
        else:
            raw = InternalGitClient(cfg).get(
                queue_api_path(path), {"ref": branch}
            ).decode("utf-8")
    else:
        raw = client.get(queue_api_path(path), {"ref": branch}).decode("utf-8")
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


def read_testing_queue(
    client: InternalGitClient | None = None, cfg: GitConfig | None = None
) -> list[dict]:
    """Read the P200-P999 testing queue from the testing branch; missing branch is empty."""
    try:
        return read_queue(
            client=client,
            cfg=cfg,
            path=TESTING_QUEUE_PATH,
            branch=TESTING_BRANCH,
        )
    except InternalGitError as exc:
        if "HTTP 404" in str(exc) or "not found" in str(exc).lower():
            return []
        raise


def task_is_valid(task: dict) -> bool:
    if not (
        task.get("id")
        and isinstance(task["id"], str)
        and TASK_ID_RE.match(task["id"])
        and task.get("repo")
        and isinstance(task["repo"], str)
        and task.get("task")
        and isinstance(task["task"], str)
    ):
        return False
    try:
        validate_repo_spec(task["repo"])
    except GoalRejected:
        return False
    return True


def priority_band(number: int) -> str:
    """Canonical priority band: P000-P099 prod, P100-P199 preprod, P200-P999 testing."""
    if number < 100:
        return BAND_P000
    if number < 200:
        return BAND_P100
    return BAND_P200


def order_queue_tasks(tasks: list[dict]) -> list[dict]:
    """Execute strictly by numeric PXXX ascending, then stable FIFO tie-break.

    P000<P001<P004<P009<P100<P199<P200<P999. Tasks with a missing or malformed
    priority sort last (fail-closed) in their original relative order; no task
    is dropped.
    """
    def rank(item: tuple[int, dict]) -> tuple[int, int, int]:
        index, task = item
        try:
            _, number = parse_task_priority(task)
        except PushPolicyError:
            return (1, 0, index)
        return (0, number, index)

    return [task for _, task in sorted(enumerate(tasks), key=rank)]


def parse_task_priority(task: dict) -> tuple[str, int]:
    """Parse canonical three-digit PXXX priorities in P000-P999; short forms are rejected."""
    raw = task.get("priority")
    if not isinstance(raw, str) or not raw.strip():
        raise PushPolicyError(
            "task priority is missing or empty; expected PXXX in P000-P999 "
            "(only P000-P099 may push directly to main)"
        )
    match = PRIORITY_RE.fullmatch(raw.strip())
    if not match:
        raise PushPolicyError(
            f"task priority {raw!r} is malformed; expected P000-P999 "
            "(P000-P099 prod/direct-main, P100-P199 preprod/task-branch, P200-P999 testing/wishlist)"
        )
    number = int(match.group(1))
    return f"P{number:03d}", number


def is_protected_main_branch(branch: str) -> bool:
    return str(branch).strip() in (MAIN_BRANCH, f"refs/heads/{MAIN_BRANCH}")


def is_testing_branch(branch: str) -> bool:
    return str(branch).strip() in (TESTING_BRANCH, f"refs/heads/{TESTING_BRANCH}")


def validate_branch_for_priority(number: int, priority: str, branch: str) -> str:
    if not branch:
        raise PushPolicyError("task target branch is empty")
    if is_protected_main_branch(branch):
        if number >= 100:
            raise PushPolicyError(
                f"non-P000-P099 priority {priority} may not push directly to main; "
                "route the task to a separate non-main task branch/PR "
                f"(P100-P199 preprod/task branch, P200-P999 testing branch '{TESTING_BRANCH}')"
            )
        return branch
    if number < 200:
        if is_testing_branch(branch):
            raise PushPolicyError(
                f"priority {priority} must use a preprod/task branch and PR, not the testing branch"
            )
        return branch
    if not is_testing_branch(branch):
        raise PushPolicyError(
            f"priority {priority} may only push to the testing branch '{TESTING_BRANCH}' "
            f"and testing queue, not {branch!r}"
        )
    return TESTING_BRANCH


def validate_task_push_policy(task: dict) -> tuple[str, str]:
    """P000-P099 may target main; P100-P199 preprod/task branch; P200-P999 testing."""
    priority, number = parse_task_priority(task)
    raw_branch = task.get("branch")
    branch = str(raw_branch).strip() if raw_branch is not None else ""
    if number < 100:
        branch = branch or BRANCH
    elif number < 200:
        task_id = str(task.get("id") or "task")
        branch = branch or f"preprod/{task_id}"
    else:
        branch = branch or TESTING_BRANCH
    return priority, validate_branch_for_priority(number, priority, branch)


def task_retry_allowed(task: dict, entry: dict | None) -> bool:
    """Launch new or retry failed queued tasks only with a valid policy.

    Stale failed state from an old malformed-priority revision must not keep a
    now-valid queued item skipped forever. A failed task stays in the queue
    until it passes its test gates; this cooldown prevents a tight retry loop.
    Permanently invalid task/goal policy is skipped until the queue is fixed
    instead of burning a worker slot on the same rejection every cooldown,
    including for a brand-new malformed queue entry with no ledger state yet.
    """
    if entry is not None and entry.get("status") != "failed":
        return False
    try:
        validate_task_push_policy(task)
        validate_task_optional_fields(task)
        task_allows_subagents(task)
        validate_goal_task(task)
        task_timeout_seconds(task)
    except (PushPolicyError, GoalRejected):
        return False
    if entry is None:
        return True
    finished = entry.get("finished_at")
    if isinstance(finished, str) and finished.strip():
        try:
            finished_at = datetime.fromisoformat(finished)
        except ValueError:
            finished_at = None
        if finished_at is not None:
            if finished_at.tzinfo is None:
                finished_at = finished_at.replace(tzinfo=timezone.utc)
            elapsed = (datetime.now(timezone.utc) - finished_at).total_seconds()
            if elapsed < FAILED_RETRY_SECONDS:
                return False
    return True


def trigger_task_should_launch(
    task: dict, entry: dict | None, active: bool
) -> bool:
    """A new trigger file is an explicit retry for a failed/blocked task id,
    but must not relaunch an active or already completed task."""
    if active:
        return False
    if entry is None:
        return True
    return entry.get("status") in {"failed", "blocked"}


def task_metadata(task: dict) -> dict:
    """Return sanitized optional cross-band metadata; task/acceptance text is never included."""
    out: dict = {}
    for key in ("requester", "origin", "linked_issue", "promoted_from"):
        value = task.get(key)
        if isinstance(value, str) and value.strip():
            out[key] = sanitize_event_value(value.strip())
    targets: list[str] = []
    for key in ("notify", "notify_targets"):
        raw = task.get(key)
        if isinstance(raw, str):
            raw = [raw]
        if isinstance(raw, list):
            for item in raw:
                if isinstance(item, str) and item.strip():
                    cleaned = sanitize_event_value(item.strip(), 120)
                    if cleaned and cleaned not in targets:
                        targets.append(cleaned)
    if targets:
        out["notify_targets"] = targets
    return out


def task_revision(task: dict) -> str:
    encoded = json.dumps(task, sort_keys=True, separators=(",", ":"), default=str)
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()[:16]


def record_seen_task(task: dict, state: dict) -> None:
    """Remember safe task metadata (never task/acceptance text) for cross-band lookups."""
    try:
        priority, _ = parse_task_priority(task)
    except PushPolicyError:
        return
    task_id = str(task.get("id") or "")
    if not task_id:
        return
    entry = {
        "id": task_id,
        "repo": str(task.get("repo") or ""),
        "priority": priority,
    }
    entry.update(task_metadata(task))
    state.setdefault("seen_tasks", {})[task_id] = entry


def event_log_file() -> Path:
    return Path(os.environ.get("AGENT_QUEUE_EVENT_LOG", str(STATE_DIR / "band-events.jsonl")))


def notify_command() -> str:
    return os.environ.get("AGENT_QUEUE_NOTIFY_CMD", "secret-alert-mail")


def append_event_record(record: dict) -> bool:
    try:
        path = event_log_file()
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(record, sort_keys=True) + "\n")
        return True
    except OSError as exc:
        print(
            f"[{now()}] band event audit write failed: {sanitize_reason(exc)}",
            file=sys.stderr,
            flush=True,
        )
        return False


def find_related_p1(task: dict, state: dict) -> dict | None:
    ref = task.get("linked_issue") or task.get("promoted_from")
    if not isinstance(ref, str) or not ref.strip():
        return None
    ref = ref.strip()
    for tid, entry in state.get("tasks", {}).items():
        if not isinstance(entry, dict):
            continue
        if tid == ref or entry.get("linked_issue") == ref:
            candidate = {"id": tid, "repo": entry.get("repo", task.get("repo"))}
            if entry.get("priority"):
                candidate["priority"] = entry["priority"]
            else:
                candidate["priority"] = "P100"
            for key in ("requester", "origin", "linked_issue", "promoted_from", "notify", "notify_targets"):
                if key in entry:
                    candidate[key] = entry[key]
            return candidate
    return None


def emit_band_event(
    event: str,
    task: dict,
    state: dict,
    *,
    related_task: dict | None = None,
    requester: str | None = None,
    dedup_suffix: str = "",
) -> dict | None:
    """Append one deduplicated cross-band event outside the agent context; never raises."""
    try:
        priority, number = parse_task_priority(task)
        task_id = str(task.get("id") or "")
        if not task_id:
            return None
        dedup_key = f"{event}:{task_id}" + (f":{dedup_suffix}" if dedup_suffix else "")
        notifications = state.setdefault("notifications", {})
        if dedup_key in notifications:
            return None
        meta = task_metadata(task)
        payload: dict = {
            "timestamp": now(),
            "event": event,
            "dedup_key": dedup_key,
            "task_id": task_id,
            "priority": priority,
            "band": priority_band(number),
            "repo": sanitize_event_value(task.get("repo", ""), 100),
        }
        if related_task:
            payload["related_task_id"] = sanitize_event_value(related_task.get("id", ""), 120)
            try:
                related_priority, related_number = parse_task_priority(related_task)
                payload["related_priority"] = related_priority
                payload["related_band"] = priority_band(related_number)
            except PushPolicyError:
                pass
            for key, value in task_metadata(related_task).items():
                if key not in payload:
                    payload[key] = value
        for key, value in meta.items():
            if key not in payload:
                payload[key] = value
        if requester is not None and str(requester).strip():
            payload["requester"] = sanitize_event_value(requester)
        subject = f"[s-agents][{event}] {priority} task {task_id}"
        body_lines = [
            "Cross-band agent-queue notification.",
            f"event: {event}",
            f"task: {task_id}",
            f"priority: {priority} ({payload['band']})",
            f"repo: {payload.get('repo', '')}",
        ]
        for key in ("related_task_id", "related_priority", "requester", "origin", "linked_issue", "promoted_from"):
            if payload.get(key):
                body_lines.append(f"{key}: {payload[key]}")
        if payload.get("notify_targets"):
            body_lines.append("notify_targets: " + ", ".join(payload["notify_targets"]))
        body_lines.append("No secrets, addresses or private URLs are included in this event.")
        delivery = {"status": "failed", "detail": "notify command unavailable"}
        try:
            command = shlex.split(notify_command()) + [
                "--kind", event,
                "--tool", "agent-queue",
                "--target", task_id,
                "--reason", event,
                "--task-id", task_id,
                "--priority", priority,
                "--repo", str(payload.get("repo", "")),
                "--subject", subject,
                "--body", "\n".join(body_lines),
            ]
            proc = subprocess.run(command, capture_output=True, text=True, timeout=15)
            if proc.returncode == 0:
                delivery = {"status": "sent", "detail": None}
            else:
                delivery = {"status": "failed", "detail": f"notify command exited {proc.returncode}"}
        except Exception as exc:
            delivery = {"status": "failed", "detail": f"notify command failed ({exc.__class__.__name__})"}
        payload["delivery"] = delivery
        append_event_record(payload)
        notifications[dedup_key] = {
            "event": event,
            "task_id": task_id,
            "at": payload["timestamp"],
            "delivery": delivery["status"],
        }
        return payload
    except Exception as exc:
        print(
            f"[{now()}] band event emission failed: {sanitize_event_value(exc)}",
            file=sys.stderr,
            flush=True,
        )
        return None


def notify_task_band_event(task: dict, state: dict) -> None:
    """P100-P199 creation notifies P000-P099/operator; P200-P999 creation/update notifies P100-P199."""
    try:
        _, number = parse_task_priority(task)
    except PushPolicyError:
        return
    record_seen_task(task, state)
    if 100 <= number < 200:
        emit_band_event("p1_created_notify_p0", task, state)
    elif number >= 200:
        related = find_related_p1(task, state)
        emit_band_event(
            "p2_feature_request_notify_p1",
            task,
            state,
            related_task=related,
            dedup_suffix=task_revision(task),
        )


def maybe_notify_p1_in_p0_merge(
    task: dict,
    state: dict,
    solution: str,
    branch: str,
    repo_dir: Path,
    cfg: GitConfig,
    askpass: Path,
) -> None:
    """When a P000-P099 main push includes a P100-P199 request, notify its requester; never raises."""
    try:
        _, number = parse_task_priority(task)
        if number >= 100 or not is_protected_main_branch(branch):
            return
        refs: set[str] = set()
        for key in ("promoted_from", "linked_issue"):
            value = task.get(key)
            if isinstance(value, str) and value.strip():
                refs.add(value.strip())
        candidates: dict[str, dict] = {}
        for tid, entry in state.get("tasks", {}).items():
            if tid == task.get("id") or not isinstance(entry, dict):
                continue
            entry_priority = entry.get("priority")
            if not isinstance(entry_priority, str):
                continue
            try:
                _, entry_number = parse_task_priority({"priority": entry_priority})
            except PushPolicyError:
                continue
            if 100 <= entry_number < 200:
                candidate = {"id": tid, "repo": entry.get("repo", task.get("repo")), "priority": entry_priority}
                for key in ("requester", "origin", "linked_issue", "promoted_from", "notify", "notify_targets"):
                    if key in entry:
                        candidate[key] = entry[key]
                candidates[tid] = candidate
        for tid, entry in state.get("seen_tasks", {}).items():
            if not isinstance(entry, dict):
                continue
            entry_priority = entry.get("priority")
            if not isinstance(entry_priority, str):
                continue
            try:
                _, entry_number = parse_task_priority({"priority": entry_priority})
            except PushPolicyError:
                continue
            if 100 <= entry_number < 200:
                candidates.setdefault(tid, dict(entry))
        for ref in refs:
            if ref not in candidates:
                candidates[ref] = {
                    "id": ref,
                    "repo": task.get("repo"),
                    "priority": "P100",
                    "requester": task.get("requester"),
                    "notify": task.get("notify"),
                    "notify_targets": task.get("notify_targets"),
                }
        p0_linked = task.get("linked_issue")
        for tid, candidate in candidates.items():
            matched = tid in refs
            if isinstance(p0_linked, str) and p0_linked and candidate.get("linked_issue") == p0_linked:
                matched = True
            if isinstance(candidate.get("linked_issue"), str) and candidate.get("linked_issue") == task.get("id"):
                matched = True
            if isinstance(candidate.get("promoted_from"), str) and candidate.get("promoted_from") == task.get("id"):
                matched = True
            if not matched:
                entry = state.get("tasks", {}).get(tid)
                commit = entry.get("commit") if isinstance(entry, dict) else None
                if isinstance(commit, str) and commit:
                    try:
                        proc = run_git(
                            ["merge-base", "--is-ancestor", commit, solution],
                            cwd=repo_dir,
                            cfg=cfg,
                            askpass=askpass,
                            psk_file=cfg.psk_file,
                        )
                        matched = proc.returncode == 0
                    except Exception:
                        pass
            if not matched:
                continue
            requester = candidate.get("requester")
            if not isinstance(requester, str) or not requester.strip():
                requester = task.get("requester")
            emit_band_event(
                "p1_included_in_p0_merge_notify_requester",
                task,
                state,
                related_task=candidate,
                requester=requester if isinstance(requester, str) else None,
                dedup_suffix=tid,
            )
    except Exception as exc:
        print(
            f"[{now()}] P100-P199 merge notification failed: {sanitize_event_value(exc)}",
            file=sys.stderr,
            flush=True,
        )


def validate_goal_task(task: dict) -> tuple[str, str]:
    if not task_is_valid(task):
        raise GoalRejected("malformed task metadata (id, repo, and task are required)")
    task_text = task.get("task")
    acceptance = task.get("acceptance")
    if not isinstance(task_text, str) or not isinstance(acceptance, str):
        raise GoalRejected("task and acceptance must both be non-empty strings")
    compact_task = "".join(task_text.split())
    compact_acceptance = "".join(acceptance.split())
    if len(compact_task) < 8:
        raise GoalRejected("trivial or empty task text")
    if len(compact_acceptance) < 8:
        raise GoalRejected("trivial or empty acceptance text")
    if len(compact_task) + len(compact_acceptance) < MIN_GOAL_COMPACT_CHARS:
        raise GoalRejected("trivial or empty goal")
    return task_text, acceptance


def build_goal_document(task: dict) -> str:
    task_text, acceptance = validate_goal_task(task)
    priority, branch = validate_task_push_policy(task)
    if is_protected_main_branch(branch):
        push_rule = (
            "- Priority P000-P099 (prod/urgent/direct fix) must be pushed directly to `main`: "
            "commit every coherent change (push-first), never leave work local or on a side "
            "branch, and let the queue coordinator perform the single push after its max "
            "post-check and pre-prod validation gates.\n"
        )
    else:
        push_rule = (
            f"- Priority {priority} must not push directly to `main`: commit and push only to "
            f"the task branch `{branch}`, then route it through a pull request/review before any "
            "merge to `main`. P100-P199 is preprod urgent; P200-P999 is testing/wishlist.\n"
        )
    check_rule = (
        f"- Before starting duplicate work, check the testing push street `{TESTING_BRANCH}` "
        f"(including `{TESTING_QUEUE_PATH}`) and the dedicated low-priority testing VM "
        f"`{TESTING_VM_NAME}` for an existing fix or in-progress change; reuse or continue it "
        "instead of reimplementing. P000-P099 prod-critical fixes still push directly to `main` "
        "when no existing fix covers them.\n"
    )
    test_rule = (
        "- P000-P099 prod fixes must include concrete, reproducible tests against the affected "
        "infrastructure/host/service (observed command output or targeted NixOS config/unit "
        "test on the actual target, not only static review). Record the exact commands and "
        "observed results in the commit body and validation evidence; failing tests leave the "
        "task queued.\n"
    )
    acceptance_block = ""
    acceptance_commands = task_acceptance_commands(task)
    if acceptance_commands:
        acceptance_block = (
            "\n## Acceptance commands (executed verbatim by the worker in this worktree)\n"
            + "\n".join(f"- `{cmd}`" for cmd in acceptance_commands)
            + "\n"
        )
    return (
        "# Immutable P0 goal\n\n"
        f"task_id: {task['id']}\n"
        f"repository: {task['repo']}\n"
        f"priority: {priority}\n"
        f"base_branch: {branch}\n\n"
        f"## Task (immutable)\n{task_text}\n\n"
        f"## Acceptance (immutable)\n{acceptance}\n"
        + acceptance_block
        + "\n## Execution rules (immutable)\n"
        + push_rule
        + check_rule
        + test_rule
        + "- Never run `nixos-rebuild` (`switch` or `boot`) inside the `s-agents` nixos-shell "
        "VM. Update the box by activating the hypervisor host generation to admit the "
        "new image candidate, then run `vm-rollout <vm>` (preferred over local-flake "
        "`vm-update <vm> <repo>`) from a current repo checkout on `s-sigma`, or `s-tau` "
        "as bare-metal fallback, after pausing/draining the queue and completing the "
        "boot/decryption/fallback gate. `vm-rollout`/`vm-update` clear the explicit stop "
        "marker via `authorize_start`; if the VM must end stopped, issue/queue "
        "`systemctl stop <vm>-vm.service` after the action is authorized (or during "
        "rollout to leave candidate pending), not before the manager command. s-agents "
        "may invoke `vm-rollout` itself only after the hypervisor's declarative s-agents "
        "SSH access is deployed.\n"
    )


def write_goal_file(job_dir: Path, task: dict) -> tuple[Path, str, str]:
    """Write the immutable goal outside the repo and return path/content/hash."""
    content = build_goal_document(task)
    digest = hashlib.sha256(content.encode("utf-8")).hexdigest()
    job_dir.mkdir(parents=True, exist_ok=True)
    goal_path = job_dir / "goal.md"
    tmp = job_dir / ".goal.md.tmp"
    tmp.write_text(content, encoding="utf-8")
    tmp.replace(goal_path)
    return goal_path, content, digest


def build_p0_context(
    repo_dir: Path, fallbacks: dict[str, str] | None = None
) -> tuple[str, list[dict[str, object]]]:
    """Render the mandatory P0 docs from the fresh checkout into one snapshot."""
    parts = [
        "# Mandatory P0 operating docs (snapshot from this run's fresh checkout)\n\n"
        "These documents are part of the P0 goal session context and are inlined "
        "in full into the system prompt on every turn. Do not skip or assume any "
        "of them is unavailable.\n\n"
    ]
    manifest: list[dict[str, object]] = []
    missing: list[str] = []
    for rel in P0_MANDATORY_DOCS:
        path = repo_dir / rel
        text: str | None = None
        if path.is_file():
            try:
                text = path.read_text(encoding="utf-8")
            except (OSError, UnicodeDecodeError) as exc:
                raise MandatoryDocsError(
                    f"mandatory P0 doc unreadable: {rel} ({exc.__class__.__name__})"
                ) from None
        if (text is None or not text.strip()) and fallbacks:
            fallback = fallbacks.get(rel)
            if isinstance(fallback, str) and fallback.strip():
                text = fallback
        if text is None:
            missing.append(rel)
            continue
        if not text.strip():
            missing.append(f"{rel} (empty)")
            continue
        data = text.encode("utf-8")
        digest = hashlib.sha256(data).hexdigest()
        manifest.append({"path": rel, "bytes": len(data), "sha256": digest})
        parts.append(f"===== BEGIN MANDATORY P0 DOC {rel} sha256={digest} =====\n")
        parts.append(text)
        if not text.endswith("\n"):
            parts.append("\n")
        parts.append(f"===== END MANDATORY P0 DOC {rel} =====\n\n")
    if missing:
        raise MandatoryDocsError(
            "mandatory P0 doc(s) missing from fresh job checkout: "
            + ", ".join(missing)
        )
    return "".join(parts), manifest


def load_main_doc_fallbacks(
    repo_dir: Path,
    branch: str,
    cfg: GitConfig,
    askpass: Path,
) -> dict[str, str]:
    """Task branches may predate an operating doc; read it from main if there."""
    if is_protected_main_branch(branch):
        return {}
    missing: list[str] = []
    for rel in P0_MANDATORY_DOCS:
        path = repo_dir / rel
        if not path.is_file() or not path.read_text(encoding="utf-8", errors="ignore").strip():
            missing.append(rel)
    if not missing:
        return {}
    fetched = False
    for psk_file in psk_attempts(cfg):
        proc = run_git(
            ["fetch", "--depth", "1", "origin", BRANCH],
            cwd=repo_dir,
            cfg=cfg,
            askpass=askpass,
            psk_file=psk_file,
        )
        if proc.returncode == 0:
            fetched = True
            break
    if not fetched:
        return {}
    fallbacks: dict[str, str] = {}
    for rel in missing:
        proc = run_git(
            ["show", f"FETCH_HEAD:{rel}"],
            cwd=repo_dir,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            fallbacks[rel] = proc.stdout
    return fallbacks


def read_available_docs(repo_dir: Path) -> dict[str, str]:
    """Read present mandatory docs from a checkout for cross-repo fallback."""
    docs: dict[str, str] = {}
    for rel in P0_MANDATORY_DOCS:
        path = repo_dir / rel
        if not path.is_file():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        if text.strip():
            docs[rel] = text
    return docs


def write_p0_context(
    job_dir: Path,
    repo_dir: Path,
    fallbacks: dict[str, str] | None = None,
) -> tuple[Path, str, list[dict[str, object]]]:
    """Write the per-run mandatory docs context snapshot into the job directory."""
    content, manifest = build_p0_context(repo_dir, fallbacks=fallbacks)
    job_dir.mkdir(parents=True, exist_ok=True)
    context_path = job_dir / "p0-context.md"
    tmp = job_dir / ".p0-context.md.tmp"
    tmp.write_text(content, encoding="utf-8")
    tmp.replace(context_path)
    return context_path, content, manifest


def extract_json_object(text: str) -> dict | None:
    """Extract the first JSON object from assistant output (tolerates prose/fences)."""
    decoder = json.JSONDecoder()
    raw = str(text or "")
    for index, char in enumerate(raw):
        if char != "{":
            continue
        try:
            obj, _end = decoder.raw_decode(raw[index:])
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict):
            return obj
    return None


def parse_segments(text: str, max_segments: int | None = None) -> list[dict]:
    limit = MAX_SEGMENTS if max_segments is None else max_segments
    obj = extract_json_object(text)
    if not isinstance(obj, dict):
        raise GoalRPCError("translator returned no JSON object with segments")
    raw_segments = obj.get("segments")
    if not isinstance(raw_segments, list) or not raw_segments:
        raise GoalRPCError("translator returned no segments")
    if len(raw_segments) > limit:
        raise GoalRPCError(
            f"translator returned {len(raw_segments)} segments (max {limit})"
        )
    id_map: dict[str, str] = {}
    used: set[str] = set()
    normalized: list[dict] = []
    for index, raw_segment in enumerate(raw_segments):
        if not isinstance(raw_segment, dict):
            raise GoalRPCError(f"translator segment {index} is not an object")
        raw_id = str(raw_segment.get("id") or f"segment-{index + 1}").strip()
        base = re.sub(r"[^A-Za-z0-9._-]+", "-", raw_id).strip("-._") or f"segment-{index + 1}"
        seg_id = base[:60]
        suffix = 2
        while seg_id in used:
            seg_id = f"{base[:56]}-{suffix}"
            suffix += 1
        used.add(seg_id)
        id_map[raw_id] = seg_id
        instruction = raw_segment.get("instruction")
        acceptance = raw_segment.get("acceptance")
        if not isinstance(instruction, str) or not instruction.strip():
            raise GoalRPCError(f"translator segment {seg_id} has no instruction")
        if not isinstance(acceptance, str) or not acceptance.strip():
            raise GoalRPCError(f"translator segment {seg_id} has no acceptance")
        deps_raw = raw_segment.get("depends_on") or []
        if not isinstance(deps_raw, list) or not all(isinstance(d, str) for d in deps_raw):
            raise GoalRPCError(f"translator segment {seg_id} has invalid depends_on")
        normalized.append(
            {
                "id": seg_id,
                "raw_id": raw_id,
                "instruction": instruction.strip(),
                "acceptance": acceptance.strip(),
                "thinking": normalize_thinking_level(raw_segment.get("thinking"), "off"),
                "depends_on": [d.strip() for d in deps_raw if d.strip()],
            }
        )
    for segment in normalized:
        deps: list[str] = []
        for dep in segment.pop("depends_on"):
            mapped = id_map.get(dep, dep)
            if mapped not in used:
                raise GoalRPCError(
                    f"translator segment {segment['id']} depends on unknown segment {dep!r}"
                )
            if mapped == segment["id"]:
                raise GoalRPCError(f"translator segment {segment['id']} depends on itself")
            if mapped not in deps:
                deps.append(mapped)
        segment["depends_on"] = deps
        segment.pop("raw_id", None)
    return normalized


def segment_waves(segments: list[dict]) -> list[list[dict]]:
    remaining = list(segments)
    done: set[str] = set()
    waves: list[list[dict]] = []
    while remaining:
        ready = [
            seg for seg in remaining
            if all(dep in done for dep in seg.get("depends_on", []))
        ]
        if not ready:
            raise GoalRPCError("translator segments contain a dependency cycle")
        waves.append(ready)
        for seg in ready:
            remaining.remove(seg)
            done.add(seg["id"])
    return waves


def build_segment_goal_document(task: dict, segment: dict) -> str:
    task_text, acceptance = validate_goal_task(task)
    priority, branch = validate_task_push_policy(task)
    return (
        "# Immutable P0 segment goal\n\n"
        f"task_id: {task['id']}\n"
        f"segment_id: {segment['id']}\n"
        f"repository: {task['repo']}\n"
        f"priority: {priority}\n"
        f"integration_branch: {branch}\n\n"
        f"## Parent task (immutable)\n{task_text}\n\n"
        f"## Segment instruction (immutable)\n{segment['instruction']}\n\n"
        f"## Segment acceptance (immutable)\n{segment['acceptance']}\n\n"
        f"## Parent acceptance (immutable)\n{acceptance}\n\n"
        "## Execution rules (immutable)\n"
        "- Work only in this segment worktree. Commit every change there; do NOT push, "
        "do NOT touch the remote, and do not edit the queue. The queue coordinator "
        "integrates all segment commits and performs the single policy-checked push.\n"
        "- Check the testing push street `testing` (including "
        f"`{TESTING_QUEUE_PATH}`) and the testing VM `{TESTING_VM_NAME}` for duplicate "
        "work when relevant.\n"
        "- Never touch protected prod-network paths or secrets, never expand SSH "
        "access, and never print or commit secret values.\n"
        "- Never run `nixos-rebuild` (`switch` or `boot`) inside s-agents.\n"
        "- Run the segment acceptance verification before GOAL DONE and show the "
        "command/output evidence in your final message and commit body.\n"
        "- For P000-P099 include concrete tests against the affected infrastructure "
        "(real target/host/service or targeted NixOS unit eval/check), not static "
        "review alone; failures must not be reported as GOAL DONE.\n"
    )


def write_segment_goal_file(
    job_dir: Path, task: dict, segment: dict
) -> tuple[Path, str, str]:
    content = build_segment_goal_document(task, segment)
    digest = hashlib.sha256(content.encode("utf-8")).hexdigest()
    job_dir.mkdir(parents=True, exist_ok=True)
    goal_path = job_dir / "goal.md"
    tmp = job_dir / ".goal.md.tmp"
    tmp.write_text(content, encoding="utf-8")
    tmp.replace(goal_path)
    return goal_path, content, digest


def run_pi_once(
    phase: str,
    prompt_text: str,
    repo_dir: Path,
    job_dir: Path,
    *,
    thinking: str,
    timeout: float,
    tools: str | None,
    task_env: dict[str, str] | None = None,
) -> str:
    """Run one non-interactive pi print call and return its final assistant text."""
    job_dir.mkdir(parents=True, exist_ok=True)
    prompt_file = job_dir / f"{phase}-prompt.md"
    prompt_file.write_text(prompt_text, encoding="utf-8")
    cmd = [
        PI,
        "--print",
        "--no-session",
        "--approve",
        "--provider",
        "deepseek",
        "--model",
        MODEL,
        "--thinking",
        thinking,
    ]
    if tools:
        cmd += ["--tools", tools]
    cmd += [
        "--",
        f"@{prompt_file}",
        f"Follow the attached {phase} instruction file exactly and output only the requested result.",
    ]
    phase_env = dict(task_env or env())
    phase_env["AGENT_QUEUE_PHASE"] = phase
    stdout_path = job_dir / f"{phase}-stdout.log"
    stderr_path = job_dir / f"{phase}-stderr.log"
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(repo_dir),
            env=phase_env,
            text=True,
            capture_output=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        raise GoalTimeoutError(f"{phase} timed out after {timeout:g}s") from None
    stdout_path.write_text(proc.stdout or "", encoding="utf-8")
    stderr_path.write_text(proc.stderr or "", encoding="utf-8")
    if proc.returncode != 0:
        detail = sanitize_reason((proc.stderr or proc.stdout or "")[-500:])
        raise GoalRPCError(f"{phase} pi exited {proc.returncode}: {detail}")
    if not proc.stdout.strip():
        raise GoalRPCError(f"{phase} returned no output")
    return proc.stdout


def task_allows_subagents(task: dict) -> bool:
    raw = task.get("subagents")
    if not isinstance(raw, bool):
        raise GoalRejected(
            "task must set boolean 'subagents' (true allows parallel segments, false forces one segment)"
        )
    return raw


def translate_task_segments(
    task: dict,
    goal_text: str,
    context_text: str,
    repo_dir: Path,
    job_dir: Path,
    timeout: float,
    task_env: dict[str, str] | None = None,
    *,
    thinking: str = "off",
    feedback: str = "",
    attempt: int = 1,
) -> list[dict]:
    thinking = normalize_thinking_level(thinking, "off")
    allow_subagents = task_allows_subagents(task)
    prompt = (
        "You are the PXXX translator/segmenter for the agent queue. "
        f"This is attempt {attempt} with thinking level `{thinking}`. "
        f"Turn the queue item into 1..{MAX_SEGMENTS} executable segments. "
        "Return ONLY a JSON object, no prose, in this shape:\n"
        '{"summary":"...","segments":[{"id":"s1","instruction":"...","acceptance":"...","thinking":"off","depends_on":[]}]}\n'
        "Rules: prefer ONE segment for a clear, self-contained task; only split when "
        "independent work genuinely benefits from parallel agents. Each segment must be "
        "concrete and independently executable in the target repo; "
        "keep segments in disjoint files where possible; use depends_on only for real ordering "
        "constraints; put concrete verification in each segment acceptance; for a clear, "
        "self-contained task prefer ONE segment over splitting it into tiny pieces; preserve the parent "
        "task acceptance, push policy, protected-path/secret/SSH rules and no-nixos-rebuild rule; "
        "never include secrets or credentials. Start subagents at thinking `off`; you may set a "
        f"segment's `thinking` to off/low/high/max, but the worker clamps it to your current `{thinking}` "
        "level. Only escalate segments when the task genuinely needs it (max may redistribute over "
        "low/off agents).\n"
        + (
            "The operator allowed subagents for this task: split into parallel independent "
            "segments only where genuinely useful; keep a clear self-contained task as one segment.\n"
            if allow_subagents
            else ""
        )
        + "\n"
        + (f"## Previous failed attempts (feedback)\n{feedback}\n\n" if feedback.strip() else "")
        + "## Parent goal (immutable)\n" + goal_text + "\n\n"
        "## Mandatory P0 context\n" + context_text
    )
    output = run_pi_once(
        "translate",
        prompt,
        repo_dir,
        job_dir,
        thinking=thinking,
        timeout=min(timeout, ONE_SHOT_TIMEOUT_SECONDS),
        tools="read,grep,find,ls",
        task_env=task_env,
    )
    segments = parse_segments(output)
    if not allow_subagents and len(segments) > 1:
        merged = single_segment(task, goal_text)
        (job_dir / "segments-planned.json").write_text(
            json.dumps(segments, indent=2) + "\n", encoding="utf-8"
        )
        segments = merged
    (job_dir / "segments.json").write_text(
        json.dumps(segments, indent=2) + "\n", encoding="utf-8"
    )
    return segments


def run_post_check(
    task: dict,
    goal_text: str,
    repo_dir: Path,
    base_head: str,
    head: str,
    job_dir: Path,
    timeout: float,
    task_env: dict[str, str],
    cfg: GitConfig,
    askpass: Path,
    *,
    thinking: str = "off",
    checks: dict | None = None,
) -> dict:
    stat_proc = run_git(
        ["diff", "--stat", f"{base_head}..{head}"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    diff_proc = run_git(
        ["diff", "--no-color", f"{base_head}..{head}"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    stat = stat_proc.stdout.strip() if stat_proc.returncode == 0 else "(diff stat unavailable)"
    diff = diff_proc.stdout if diff_proc.returncode == 0 else ""
    if len(diff) > 60000:
        diff = diff[:60000] + "\n[diff truncated]\n"
    checks_json = json.dumps(checks or {}, sort_keys=True)
    if len(checks_json) > 4000:
        checks_json = checks_json[:4000] + "\n[checks truncated]"
    prompt = (
        "You are the POST-CHECK reviewer for a completed agent-queue item. "
        f"Current thinking level is `{thinking}`; start with `off` and let the worker escalate "
        "only when repeated failures show it is necessary. "
        "Review the immutable task and acceptance against the integrated diff and the "
        "deterministic check results. "
        "Do not modify files. Return ONLY JSON: "
        '{"ok": true|false, "issues": ["..."], "needs_validation": true|false, "validation_hint": "..."}\n'
        "ok=true only when the diff plausibly satisfies the task and acceptance with no obvious "
        "policy/privacy/protected-path/completeness violation. List concrete issues. Set "
        "needs_validation=true when runtime tests, builds or acceptance commands must be run "
        "before prod testing.\n\n"
        "## Parent goal (immutable)\n" + goal_text + "\n\n"
        "## Deterministic checks\n" + checks_json + "\n\n"
        "## Integrated diff stat\n" + stat + "\n\n"
        "## Integrated diff\n" + diff
    )
    output = run_pi_once(
        "postcheck",
        prompt,
        repo_dir,
        job_dir,
        thinking=thinking,
        timeout=min(timeout, ONE_SHOT_TIMEOUT_SECONDS),
        tools="read,grep,find,ls",
        task_env=task_env,
    )
    obj = extract_json_object(output)
    if not isinstance(obj, dict) or not isinstance(obj.get("ok"), bool):
        raise GoalRPCError("post-check returned invalid JSON (missing boolean ok)")
    issues = obj.get("issues") if isinstance(obj.get("issues"), list) else []
    issues = [str(item) for item in issues]
    result = {
        "ok": bool(obj["ok"]),
        "issues": issues,
        "needs_validation": bool(obj.get("needs_validation", False)),
        "validation_hint": str(obj.get("validation_hint") or ""),
    }
    (job_dir / "postcheck.json").write_text(
        json.dumps(result, indent=2) + "\n", encoding="utf-8"
    )
    if not result["ok"]:
        detail = "; ".join(issues)[:500] or "no issues provided"
        raise GoalRPCError(f"post-check rejected: {detail}")
    return result


def run_preprod_validation(
    task: dict,
    goal_text: str,
    postcheck: dict,
    repo_dir: Path,
    job_dir: Path,
    timeout: float,
    task_env: dict[str, str],
    *,
    thinking: str = "off",
    checks: dict | None = None,
) -> dict:
    hint = str(postcheck.get("validation_hint") or "")
    checks_json = json.dumps(checks or {}, sort_keys=True)
    if len(checks_json) > 4000:
        checks_json = checks_json[:4000] + "\n[checks truncated]"
    acceptance_commands = task_acceptance_commands(task)
    changed = [
        str(rel)
        for rel in ((checks or {}).get("changed_files") or [])
        if isinstance(rel, str)
    ]
    changed_list = "\n".join(f"- {rel}" for rel in changed) or "- (none)"
    acceptance_block = "\n".join(
        f"- {cmd}" for cmd in acceptance_commands
    ) or "- (none declared)"
    prompt = (
        "You are the pre-prod validation agent for a completed agent-queue item. "
        f"Current thinking level is `{thinking}`; start with `off` and escalate only when needed. "
        "You are the last gate before the push: do not trust the diff or the worker's "
        "deterministic checks alone. Use bash/read/grep/find/ls only (read-only). "
        "Actually EXECUTE repo checks from the validation repo directory: every task "
        "acceptance command below (exact commands, run in the validation repo directory), "
        "`bash run-all-tests.sh` when that file exists, and the relevant nix/test checks "
        "for the changed files. Then inspect the produced outputs and the integrated diff "
        "(including `git show --stat`/`git diff` output) and confirm every task/acceptance "
        "requirement is implemented and applied, not only described. Reject (ok=false) "
        "docs-only results when code or tests are required, and reject patches that were "
        "described but not applied. Do not edit files, do not commit, do not push, and leave "
        "the working tree clean. ok=true requires non-empty evidence with the observed "
        "output and explicit commands. Return ONLY JSON: "
        '{"ok": true|false, "evidence": "...", "commands": ["..."]}\n\n'
        f"Validation hint from max post-check: {hint or '(none)'}\n"
        f"Post-check JSON: {json.dumps(postcheck)}\n\n"
        "## Task acceptance commands (execute verbatim in the repo worktree)\n"
        + acceptance_block
        + "\n\n## Changed files\n"
        + changed_list
        + "\n\n## Deterministic checks\n"
        + checks_json
        + "\n\n## Parent goal (immutable)\n"
        + goal_text
    )
    output = run_pi_once(
        "validate",
        prompt,
        repo_dir,
        job_dir,
        thinking=thinking,
        timeout=min(timeout, ONE_SHOT_TIMEOUT_SECONDS),
        tools="read,bash,grep,find,ls",
        task_env=task_env,
    )
    obj = extract_json_object(output)
    if not isinstance(obj, dict) or not isinstance(obj.get("ok"), bool):
        raise GoalRPCError("pre-prod validation returned invalid JSON (missing boolean ok)")
    commands = [
        str(item)
        for item in (obj.get("commands") if isinstance(obj.get("commands"), list) else [])
        if str(item).strip()
    ]
    result = {
        "ok": bool(obj["ok"]),
        "evidence": str(obj.get("evidence") or "").strip(),
        "commands": commands,
    }
    (job_dir / "validation.json").write_text(
        json.dumps(result, indent=2) + "\n", encoding="utf-8"
    )
    if not result["ok"]:
        detail = result["evidence"][:500] or "validation reported failure"
        raise GoalRPCError(f"pre-prod validation failed: {detail}")
    if not result["evidence"]:
        raise GoalRPCError(
            "pre-prod validation failed: empty evidence without observed result"
        )
    if not result["commands"]:
        raise GoalRPCError(
            "pre-prod validation failed: no explicit commands/evidence"
        )
    return result


def python_parse_errors(
    repo_dir: Path, base_head: str, head: str, cfg: GitConfig, askpass: Path
) -> dict[str, str]:
    proc = run_git(
        ["diff", "--name-only", "--diff-filter=ACMR", f"{base_head}..{head}"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    if proc.returncode != 0:
        return {}
    errors: dict[str, str] = {}
    for rel in [line.strip() for line in proc.stdout.splitlines() if line.strip()]:
        if not rel.endswith(".py"):
            continue
        path = repo_dir / rel
        if not path.is_file():
            continue
        try:
            compile(path.read_text(encoding="utf-8"), str(path), "exec")
        except (SyntaxError, IndentationError, UnicodeDecodeError, ValueError) as exc:
            errors[rel] = sanitize_reason(str(exc))[:500]
    return errors


def repair_python_parse_errors(
    task: dict,
    goal_text: str,
    repo_dir: Path,
    base_head: str,
    head: str,
    job_dir: Path,
    timeout: float,
    task_env: dict[str, str],
    cfg: GitConfig,
    askpass: Path,
    log,
) -> str:
    """If changed .py files have parse errors, spawn a high-thinking self-check agent."""
    errors = python_parse_errors(repo_dir, base_head, head, cfg, askpass)
    if not errors:
        return head
    log.write(
        f"[{now()}] ESCAPE HATCH: python parse error(s) detected: "
        + ", ".join(sorted(errors))
        + "; spawning self-check agent with model="
        f"{MODEL} thinking=high\n"
    )
    log.flush()
    error_text = "\n".join(f"- {rel}: {msg}" for rel, msg in sorted(errors.items()))
    prompt = (
        "ESCAPE HATCH: You are the self-check repair agent for the agent queue. "
        "Python parse/compile errors were detected in changed files after segment "
        "integration. This is an explicit, audited escape hatch, not a normal path: "
        f"use `{MODEL}` with thinking `high` to inspect and fix ONLY the parsing/syntax "
        "errors in the listed files, re-check by parsing them, and commit the repair "
        "with a subject starting `fix(parse-selfcheck):`. Do not touch any other file "
        "or make unrelated changes, do not push, and leave the working tree clean. "
        "Never touch protected prod-network paths, secrets, queue files or SSH access; "
        "never use deepseek-v4-pro. Return ONLY JSON: "
        "{\"fixed\": true, \"files\": [\"...\"]}.\n\n"
        f"Parse errors:\n{error_text}\n\n"
        "## Parent goal (immutable)\n" + goal_text
    )
    output = run_pi_once(
        "selfcheck",
        prompt,
        repo_dir,
        job_dir,
        thinking="high",
        timeout=min(timeout, ONE_SHOT_TIMEOUT_SECONDS),
        tools="read,edit,write,bash,grep,find,ls",
        task_env=task_env,
    )
    obj = extract_json_object(output)
    if not isinstance(obj, dict) or obj.get("fixed") is not True:
        raise GoalRPCError("python parse self-check agent did not report fixed=true")
    ensure_working_tree_clean(repo_dir, cfg, askpass, cfg.psk_file)
    new_head = rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)
    changed_proc = run_git(
        ["diff", "--name-only", f"{head}..{new_head}"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    touched = {
        line.strip()
        for line in (changed_proc.stdout or "").splitlines()
        if line.strip()
    }
    unrelated = sorted(touched - set(errors))
    if unrelated:
        raise GoalRPCError(
            "parse self-check escape hatch touched unrelated file(s): "
            + ", ".join(unrelated)
        )
    subject_proc = run_git(
        ["log", "-1", "--format=%s", new_head],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    subject = subject_proc.stdout.strip() if subject_proc.returncode == 0 else ""
    if not subject.startswith("fix(parse-selfcheck):"):
        proc = run_git(
            [
                "commit",
                "--amend",
                "-m",
                "fix(parse-selfcheck): repair python parse error in "
                + ", ".join(sorted(errors)),
            ],
            cwd=repo_dir,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                "failed to label parse self-check escape hatch commit: "
                + (git_failure_detail(proc, cfg) or "unknown error")
            )
        new_head = rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)
    remaining = python_parse_errors(repo_dir, base_head, new_head, cfg, askpass)
    if remaining:
        detail = "; ".join(
            f"{rel}: {msg}" for rel, msg in sorted(remaining.items())
        )[:500]
        raise GoalRPCError(f"python parse self-check did not fix: {detail}")
    info = {
        "escape_hatch": True,
        "trigger": "python_parse_error",
        "model": MODEL,
        "thinking": "high",
        "files": sorted(errors),
        "errors": errors,
        "before_commit": head,
        "after_commit": new_head,
        "commit_subject": "fix(parse-selfcheck): repair python parse error",
    }
    (job_dir / "parse-selfcheck.json").write_text(
        json.dumps(info, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    log.write(
        f"[{now()}] ESCAPE HATCH: python parse self-check repaired commit={new_head} "
        f"files={','.join(sorted(errors))}\n"
    )
    log.flush()
    return new_head


def task_named_list(task: dict, key: str) -> list[str]:
    raw = task.get(key)
    values = [raw] if isinstance(raw, str) else raw if isinstance(raw, list) else []
    out: list[str] = []
    for value in values:
        if not isinstance(value, str):
            continue
        cleaned = value.strip()
        if cleaned and re.fullmatch(r"[A-Za-z0-9@_.-]{1,120}", cleaned):
            if cleaned not in out:
                out.append(cleaned)
    return out


def candidate_check_hosts(task: dict, changed_files: list[str]) -> list[str]:
    hosts: set[str] = set(task_named_list(task, "verify_hosts"))
    for rel in changed_files:
        match = HOST_PATH_RE.match(rel)
        if match:
            hosts.add(match.group(1))
    text = f"{task.get('task', '')}\n{task.get('acceptance', '')}"
    for match in HOST_CANDIDATE_RE.finditer(text):
        token = match.group(1)
        while token:
            if len(token) >= 3 and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", token):
                hosts.add(token)
            if "-" not in token:
                break
            token = token.rsplit("-", 1)[0]
            if len(token) < 3:
                break
    return sorted(hosts)


def candidate_check_units(
    task: dict, changed_files: list[str], repo_dir: Path
) -> list[str]:
    units: set[str] = set(task_named_list(task, "verify_units"))
    text = f"{task.get('task', '')}\n{task.get('acceptance', '')}"
    for pattern in (UNIT_SCRIPT_DRV_RE, UNIT_SERVICE_DRV_RE):
        for match in pattern.finditer(text):
            units.add(match.group(1))
    for rel in changed_files:
        if not rel.endswith(".nix"):
            continue
        path = repo_dir / rel
        try:
            content = path.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        for match in SERVICE_NAME_RE.finditer(content):
            name = match.group(1) or match.group(2)
            if name:
                units.add(name)
    return sorted(
        unit
        for unit in units
        if re.fullmatch(r"[A-Za-z0-9@_.-]{1,120}", unit)
    )


def changed_files_between(
    repo_dir: Path,
    base_head: str,
    head: str,
    cfg: GitConfig,
    askpass: Path,
) -> list[str]:
    proc = run_git(
        ["diff", "--name-only", "--diff-filter=ACMR", f"{base_head}..{head}"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            "failed to list changed files: "
            + (git_failure_detail(proc, cfg) or "unknown error")
        )
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def sanitize_check_output(
    text: object, cfg: GitConfig | None = None, limit: int = 4000
) -> str:
    value = str(text or "")
    if cfg is not None:
        if cfg.endpoint:
            value = value.replace(cfg.endpoint, "<internal-git-endpoint>")
            value = value.replace(
                cfg.endpoint.rstrip("/"), "<internal-git-endpoint>"
            )
        if cfg.psk:
            value = value.replace(cfg.psk, "<redacted>")
        if cfg.previous_psk:
            value = value.replace(cfg.previous_psk, "<redacted>")
    value = URL_RE.sub("<url>", value)
    value = QUERY_RE.sub("", value)
    return value[-limit:] if len(value) > limit else value


def run_check_command(
    cmd: list[str],
    *,
    cwd: Path,
    timeout: float,
    env_extra: dict[str, str] | None = None,
) -> subprocess.CompletedProcess:
    e = env()
    if env_extra:
        e.update(env_extra)
    try:
        return subprocess.run(
            cmd,
            cwd=str(cwd),
            env=e,
            text=True,
            capture_output=True,
            timeout=timeout,
        )
    except FileNotFoundError:
        return subprocess.CompletedProcess(
            cmd, 127, "", f"command not found: {cmd[0]}"
        )
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout or ""
        err = exc.stderr or ""
        if isinstance(out, bytes):
            out = out.decode("utf-8", "replace")
        if isinstance(err, bytes):
            err = err.decode("utf-8", "replace")
        return subprocess.CompletedProcess(
            cmd,
            124,
            str(out),
            f"{err}\ncommand timed out after {timeout:g}s".strip(),
        )


def check_record(
    name: str,
    command: list[str],
    proc: subprocess.CompletedProcess,
    cfg: GitConfig,
    *,
    include_output: bool = True,
) -> dict:
    combined = (proc.stdout or "") + (
        "\n" + proc.stderr if proc.stderr else ""
    )
    output = "" if proc.returncode == 0 and not include_output else sanitize_check_output(
        combined, cfg
    )
    return {
        "name": name,
        "ok": proc.returncode == 0,
        "command": list(command),
        "returncode": proc.returncode,
        "output": output,
    }


def nix_check_targets_expression(hosts: list[str], units: list[str]) -> str:
    nix_list = lambda values: "[ " + " ".join(json.dumps(value) for value in values) + " ]"
    return (
        "let\n"
        "  f = builtins.getFlake (toString ./.);\n"
        f"  hosts = {nix_list(hosts)};\n"
        f"  units = {nix_list(units)};\n"
        "  existing = builtins.filter (h: builtins.hasAttr h f.nixosConfigurations) hosts;\n"
        "  contextDrvs = value: builtins.filter "
        "(p: builtins.match \".*\\\\.drv\" p != null) "
        "(builtins.attrNames (builtins.getContext value));\n"
        "  unitDrvs = h: u: let svc = "
        "f.nixosConfigurations.${h}.config.systemd.services.${u} or null; "
        "in if svc == null then [] else contextDrvs (svc.script or \"\");\n"
        "  perHost = h: builtins.listToAttrs (map "
        "(u: { name = u; value = unitDrvs h u; }) units);\n"
        "in builtins.listToAttrs (map "
        "(h: { name = h; value = perHost h; }) existing)\n"
    )


def format_failed_checks(checks: dict, limit: int = 4000) -> str:
    lines: list[str] = []
    for item in checks.get("checks", []):
        if not isinstance(item, dict) or item.get("ok"):
            continue
        command = " ".join(str(part) for part in item.get("command", [])[:6])
        output = str(item.get("output") or "").strip()
        lines.append(
            f"- {item.get('name', 'check')} exit={item.get('returncode')}: {command}"
            + (f"\n{output}" if output else "")
        )
    text = "\n".join(lines)
    return text[-limit:] if len(text) > limit else text


def run_deterministic_checks(
    task: dict,
    repo_dir: Path,
    base_head: str,
    head: str,
    job_dir: Path,
    timeout: float,
    cfg: GitConfig,
    askpass: Path,
    log,
) -> dict:
    changed = changed_files_between(
        repo_dir, base_head, head, cfg, askpass
    )
    checks: list[dict] = []
    nix_files = [
        rel
        for rel in changed
        if rel.endswith(".nix") and (repo_dir / rel).is_file()
    ]
    if nix_files:
        cmd = ["nixpkgs-fmt", "--check", *nix_files]
        proc = run_check_command(
            cmd,
            cwd=repo_dir,
            timeout=min(timeout, CHECK_COMMAND_TIMEOUT_SECONDS),
        )
        checks.append(check_record("nix-format", cmd, proc, cfg))
        for rel in nix_files:
            cmd = ["nix-instantiate", "--parse", rel]
            proc = run_check_command(
                cmd,
                cwd=repo_dir,
                timeout=min(timeout, CHECK_COMMAND_TIMEOUT_SECONDS),
            )
            checks.append(
                check_record(
                    f"nix-parse:{rel}",
                    cmd,
                    proc,
                    cfg,
                    include_output=False,
                )
            )
    shell_files = [
        rel
        for rel in changed
        if rel.endswith(".sh") and (repo_dir / rel).is_file()
    ]
    if shell_files:
        cmd = ["shellcheck", "--severity=error", *shell_files]
        proc = run_check_command(
            cmd,
            cwd=repo_dir,
            timeout=min(timeout, CHECK_COMMAND_TIMEOUT_SECONDS),
        )
        checks.append(check_record("shellcheck", cmd, proc, cfg))
    hosts = candidate_check_hosts(task, changed)
    units = candidate_check_units(task, changed, repo_dir)
    targets: dict = {}
    explicit_verify = bool(
        task_named_list(task, "verify_hosts")
        or task_named_list(task, "verify_units")
    )
    if (nix_files or explicit_verify) and hosts and units:
        expr = nix_check_targets_expression(hosts, units)
        cmd = ["nix", "eval", "--impure", "--json", "--expr", expr]
        proc = run_check_command(
            cmd,
            cwd=repo_dir,
            timeout=min(timeout, CHECK_COMMAND_TIMEOUT_SECONDS),
        )
        checks.append(
            check_record(
                "nix-eval-targets",
                ["nix", "eval", "--impure", "--json", "--expr", "<targets>"],
                proc,
                cfg,
            )
        )
        if proc.returncode == 0:
            try:
                parsed = json.loads(proc.stdout or "{}")
                if isinstance(parsed, dict):
                    targets = parsed
            except json.JSONDecodeError:
                checks.append(
                    {
                        "name": "nix-eval-targets-json",
                        "ok": False,
                        "command": ["nix", "eval", "--json"],
                        "returncode": 1,
                        "output": "invalid JSON from nix eval",
                    }
                )
    drvs: list[str] = []
    for host_map in targets.values():
        if not isinstance(host_map, dict):
            continue
        for drv_list in host_map.values():
            if not isinstance(drv_list, list):
                continue
            for drv in drv_list:
                if (
                    isinstance(drv, str)
                    and drv.startswith("/nix/store/")
                    and drv.endswith(".drv")
                    and drv not in drvs
                ):
                    drvs.append(drv)
    if drvs:
        cmd = ["nix-store", "--realise", *drvs]
        proc = run_check_command(
            cmd,
            cwd=repo_dir,
            timeout=min(timeout, NIX_CHECK_TIMEOUT_SECONDS),
        )
        checks.append(check_record("nix-realise-targets", cmd, proc, cfg))
    result = {
        "ok": all(item.get("ok") for item in checks),
        "checks": checks,
        "hosts": hosts,
        "units": units,
        "changed_files": changed,
        "targets": targets,
    }
    checks_path = job_dir / "checks.json"
    checks_path.write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    failed = [item for item in checks if not item.get("ok")]
    if failed:
        log.write(
            f"[{now()}] deterministic checks failed: "
            + ", ".join(str(item.get("name")) for item in failed)
            + f" (hosts={','.join(hosts) or '-'} units={','.join(units) or '-'})\n"
        )
    else:
        log.write(
            f"[{now()}] deterministic checks ok: {len(checks)} check(s), "
            f"{len(drvs)} target derivations "
            f"(hosts={','.join(hosts) or '-'} units={','.join(units) or '-'})\n"
        )
    log.flush()
    return result


def task_acceptance_commands(task: dict) -> list[str]:
    """Task `acceptance_commands`: exact shell commands run in each repo worktree."""
    raw = task.get("acceptance_commands")
    if raw is None:
        return []
    if not isinstance(raw, list) or not all(
        isinstance(item, str) and item.strip() for item in raw
    ):
        raise GoalRejected(
            "optional acceptance_commands must be a list of non-empty strings"
        )
    return list(raw)


def run_acceptance_checks(
    task: dict,
    repo_dir: Path,
    checks: dict,
    job_dir: Path,
    timeout: float,
    cfg: GitConfig,
) -> dict:
    """Run the task's exact acceptance_commands and run-all-tests.sh (repo
    root or any changed-file directory). Any nonzero result fails closed."""
    commands = task_acceptance_commands(task)
    changed = [
        str(rel)
        for rel in (checks.get("changed_files") or [])
        if isinstance(rel, str)
    ]
    script_dirs: list[Path] = []
    if (repo_dir / "run-all-tests.sh").is_file():
        script_dirs.append(repo_dir)
    for rel in changed:
        parent = (repo_dir / rel).parent
        if (parent / "run-all-tests.sh").is_file() and parent not in script_dirs:
            script_dirs.append(parent)
    records: list[dict] = []
    for command in commands:
        proc = run_check_command(
            ["/bin/sh", "-c", command],
            cwd=repo_dir,
            timeout=min(timeout, CHECK_COMMAND_TIMEOUT_SECONDS),
        )
        records.append(
            check_record(f"acceptance_command:{command}", [command], proc, cfg)
        )
    for script_dir in script_dirs:
        label = script_dir.relative_to(repo_dir)
        cmd = ["bash", "run-all-tests.sh"]
        proc = run_check_command(
            cmd,
            cwd=script_dir,
            timeout=min(timeout, CHECK_COMMAND_TIMEOUT_SECONDS),
        )
        name = "run-all-tests.sh" + (
            f":{label}" if str(label) not in ("", ".") else ""
        )
        records.append(check_record(name, cmd, proc, cfg))
    result = {
        "ok": all(item.get("ok") for item in records),
        "checks": records,
        "commands": commands,
        "run_all_tests": [
            str(path.relative_to(repo_dir)) or "." for path in script_dirs
        ],
    }
    # Shortcut: acceptance tests that leave untracked/modified files behind
    # are reported as failed; the worker requires a clean worktree so it does
    # not commit test byproducts silently (drop the test artifacts instead).
    status_cmd = ["git", "status", "--porcelain"]
    status_proc = run_check_command(status_cmd, cwd=repo_dir, timeout=60)
    dirty = status_proc.stdout.strip() if status_proc.returncode == 0 else ""
    if status_proc.returncode == 0 and dirty:
        records.append(
            {
                "name": "acceptance-worktree-clean",
                "ok": False,
                "command": status_cmd,
                "returncode": 1,
                "output": sanitize_check_output(dirty, cfg),
            }
        )
        result["ok"] = False
    (job_dir / "acceptance-checks.json").write_text(
        json.dumps(result, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    return result


def repair_deterministic_checks(
    task: dict,
    goal_text: str,
    repo_dir: Path,
    base_head: str,
    head: str,
    checks: dict,
    job_dir: Path,
    timeout: float,
    task_env: dict[str, str],
    cfg: GitConfig,
    askpass: Path,
    log,
    *,
    thinking: str,
) -> tuple[str, dict]:
    changed = set(checks.get("changed_files") or [])
    failed_acceptance = [
        item
        for item in (checks.get("acceptance") or {}).get("checks", [])
        if isinstance(item, dict) and not item.get("ok")
    ]
    failed_text = format_failed_checks(checks)
    if failed_acceptance:
        failed_text = (
            failed_text
            + "\n\n## Failing acceptance tests\n"
            + format_failed_checks({"checks": failed_acceptance})
        )
    prompt = (
        "You are the deterministic self-check repair agent for the agent queue. "
        f"Current thinking level is `{thinking}`. A hard post-change check or acceptance "
        "test failed. "
        "Fix ONLY the cause of the failing check in the already changed files, "
        "using the exact command/output evidence below. Do not push, do not touch "
        "unrelated files, do not touch protected prod-network paths/secrets or the "
        "queue, and leave the working tree clean. Commit the repair with a subject "
        "starting `fix(deterministic-check):`. Return ONLY JSON: "
        '{"fixed": true, "files": ["..."]}.\n\n'
        f"## Changed files\n{', '.join(sorted(changed)) or '(none)'}\n\n"
        f"## Failing checks\n{failed_text or '(no details)'}\n\n"
        "## Parent goal (immutable)\n" + goal_text
    )
    output = run_pi_once(
        "deterministic-repair",
        prompt,
        repo_dir,
        job_dir,
        thinking=thinking,
        timeout=min(timeout, ONE_SHOT_TIMEOUT_SECONDS),
        tools="read,edit,write,bash,grep,find,ls",
        task_env=task_env,
    )
    obj = extract_json_object(output)
    if not isinstance(obj, dict) or obj.get("fixed") is not True:
        raise DeterministicCheckError(
            "deterministic repair agent did not report fixed=true"
        )
    ensure_working_tree_clean(repo_dir, cfg, askpass, cfg.psk_file)
    new_head = rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)
    if new_head == head:
        raise DeterministicCheckError(
            "deterministic repair agent did not create a new commit"
        )
    touched = set(
        changed_files_between(repo_dir, head, new_head, cfg, askpass)
    )
    unrelated = sorted(touched - changed)
    if unrelated:
        raise DeterministicCheckError(
            "deterministic repair touched unrelated file(s): "
            + ", ".join(unrelated)
        )
    subject_proc = run_git(
        ["log", "-1", "--format=%s", new_head],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    subject = subject_proc.stdout.strip() if subject_proc.returncode == 0 else ""
    if not subject.startswith("fix(deterministic-check):"):
        proc = run_git(
            [
                "commit",
                "--amend",
                "-m",
                "fix(deterministic-check): repair failing checks",
            ],
            cwd=repo_dir,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                "failed to label deterministic repair commit: "
                + (git_failure_detail(proc, cfg) or "unknown error")
            )
        new_head = rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)
    info = {
        "deterministic_check": True,
        "thinking": thinking,
        "before_commit": head,
        "after_commit": new_head,
        "files": sorted(changed),
        "failed_checks": [
            item.get("name")
            for item in checks.get("checks", [])
            if isinstance(item, dict) and not item.get("ok")
        ],
    }
    (job_dir / "deterministic-check.json").write_text(
        json.dumps(info, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    log.write(
        f"[{now()}] deterministic repair commit={new_head} "
        f"files={','.join(sorted(changed))} thinking={thinking}\n"
    )
    log.flush()
    return new_head, info


def add_segment_worktree(
    repo_dir: Path, dest: Path, cfg: GitConfig, askpass: Path
) -> None:
    if dest.exists():
        shutil.rmtree(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    proc = run_git(
        ["worktree", "add", "--detach", str(dest), "HEAD"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"git worktree add failed: {git_failure_detail(proc, cfg) or 'unknown error'}"
        )


def remove_segment_worktree(
    repo_dir: Path, dest: Path, cfg: GitConfig, askpass: Path
) -> None:
    if dest.exists():
        run_git(
            ["worktree", "remove", "--force", str(dest)],
            cwd=repo_dir,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        if dest.exists():
            shutil.rmtree(dest, ignore_errors=True)
    run_git(
        ["worktree", "prune"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )


def integrate_segment_commit(
    repo_dir: Path, commit: str, cfg: GitConfig, askpass: Path
) -> str:
    proc = run_git(
        ["cherry-pick", commit],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    if proc.returncode != 0:
        run_git(
            ["cherry-pick", "--abort"],
            cwd=repo_dir,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        raise GoalRPCError(
            f"segment integration conflict for {commit[:12]}: "
            f"{git_failure_detail(proc, cfg) or 'unknown error'}"
        )
    return rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)


def rebase_onto_remote(
    repo_dir: Path, branch: str, cfg: GitConfig, askpass: Path
) -> str:
    probe = run_git_auth(
        ["ls-remote", "--exit-code", "--heads", "origin", f"refs/heads/{branch}"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
    )
    if probe.returncode == 2:
        # A new preprod/task branch has no remote tip to rebase onto yet.
        return rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)
    if probe.returncode != 0:
        raise RuntimeError(
            f"remote branch probe failed: {git_failure_detail(probe, cfg) or 'unknown error'}"
        )
    proc = run_git_auth(
        ["fetch", "--quiet", "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"fetch before push failed: {git_failure_detail(proc, cfg) or 'unknown error'}"
        )
    remote_tip = rev_parse(
        repo_dir, f"refs/remotes/origin/{branch}", cfg, askpass, cfg.psk_file
    )
    head = rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)
    if remote_tip != head:
        proc = run_git(
            ["rebase", remote_tip],
            cwd=repo_dir,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        if proc.returncode != 0:
            run_git(
                ["rebase", "--abort"],
                cwd=repo_dir,
                cfg=cfg,
                askpass=askpass,
                psk_file=cfg.psk_file,
            )
            raise RuntimeError(
                f"rebase onto remote {branch} failed: "
                f"{git_failure_detail(proc, cfg) or 'unknown error'}"
            )
    return rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)


@dataclass
class SegmentWork:
    task: dict
    segment: dict
    worktree: Path
    integration_dir: Path
    job_dir: Path
    goal_file: Path
    context_file: Path
    spec_hash: str
    base_head: str
    timeout: float
    thinking: str
    task_env: dict[str, str]
    cfg: GitConfig
    askpass: Path
    session_dir: Path
    done: threading.Event = field(default_factory=threading.Event)
    result: GoalRunResult | None = None
    error: BaseException | None = None


SEGMENT_QUEUE: pyqueue.Queue[SegmentWork | None] = pyqueue.Queue()
SEGMENT_WORKERS_LOCK = threading.Lock()
SEGMENT_WORKERS_STARTED = 0


def execute_segment(work: SegmentWork) -> GoalRunResult:
    seg_env = dict(work.task_env)
    seg_env["AGENT_QUEUE_SEGMENT_ID"] = str(work.segment["id"])
    result = run_goal_rpc(
        work.goal_file,
        work.context_file,
        work.spec_hash,
        work.task,
        work.worktree,
        work.job_dir,
        work.session_dir,
        work.timeout,
        task_env=seg_env,
        thinking=work.thinking,
    )
    solution = resolve_new_solution_commit(
        work.worktree,
        result.solution,
        work.base_head,
        work.cfg,
        work.askpass,
    )
    result.solution = solution
    ensure_working_tree_clean(
        work.worktree, work.cfg, work.askpass, work.cfg.psk_file
    )
    return result


def segment_worker_loop() -> None:
    while True:
        work = SEGMENT_QUEUE.get()
        if work is None:
            SEGMENT_QUEUE.task_done()
            return
        try:
            work.result = execute_segment(work)
        except BaseException as exc:  # noqa: BLE001 - propagated through work.error
            work.error = exc
        finally:
            work.done.set()
            SEGMENT_QUEUE.task_done()


def ensure_segment_workers() -> None:
    global SEGMENT_WORKERS_STARTED
    with SEGMENT_WORKERS_LOCK:
        while SEGMENT_WORKERS_STARTED < SEGMENT_WORKERS:
            SEGMENT_WORKERS_STARTED += 1
            thread = threading.Thread(
                target=segment_worker_loop,
                name=f"agent-segment-{SEGMENT_WORKERS_STARTED}",
                daemon=True,
            )
            thread.start()


def run_segments(
    task: dict,
    segments: list[dict],
    repo_dir: Path,
    context_path: Path,
    context_text: str,
    job_dir: Path,
    timeout: float,
    task_env: dict[str, str],
    cfg: GitConfig,
    askpass: Path,
    log,
    *,
    planner_level: str = "off",
) -> tuple[GoalRunResult | None, str]:
    ensure_segment_workers()
    blocked_result: GoalRunResult | None = None
    segment_timeout = min(timeout, SEGMENT_TIMEOUT_SECONDS)
    for wave in segment_waves(segments):
        works: list[tuple[dict, SegmentWork]] = []
        try:
            for segment in wave:
                seg_job_dir = job_dir / "segments" / segment["id"]
                seg_job_dir.mkdir(parents=True, exist_ok=True)
                worktree = job_dir / "worktrees" / segment["id"]
                add_segment_worktree(repo_dir, worktree, cfg, askpass)
                goal_path, goal_text, _goal_sha = write_segment_goal_file(
                    seg_job_dir, task, segment
                )
                spec_hash = hashlib.sha256(
                    (goal_text + context_text).encode("utf-8")
                ).hexdigest()
                work = SegmentWork(
                    task=task,
                    segment=segment,
                    worktree=worktree,
                    integration_dir=repo_dir,
                    job_dir=seg_job_dir,
                    goal_file=goal_path,
                    context_file=context_path,
                    spec_hash=spec_hash,
                    base_head=rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file),
                    timeout=segment_timeout,
                    thinking=clamp_thinking_level(
                        segment.get("thinking"), planner_level
                    ),
                    task_env=task_env,
                    cfg=cfg,
                    askpass=askpass,
                    session_dir=STATE_DIR / "sessions",
                )
                works.append((segment, work))
                log.write(
                    f"[{now()}] queued segment {segment['id']} wave={len(works)} "
                    f"base={work.base_head[:12]}\n"
                )
                log.flush()
                SEGMENT_QUEUE.put(work)
            for _segment, work in works:
                work.done.wait()
            error = next((work.error for _seg, work in works if work.error is not None), None)
            if error is not None:
                raise error
            for _segment, work in works:
                assert work.result is not None
                integrated = integrate_segment_commit(
                    repo_dir, work.result.solution, cfg, askpass
                )
                log.write(
                    f"[{now()}] integrated segment {work.segment['id']} "
                    f"commit={integrated}\n"
                )
                log.flush()
                if work.result.kind == "blocked":
                    blocked_result = work.result
        finally:
            for _segment, work in works:
                remove_segment_worktree(repo_dir, work.worktree, cfg, askpass)
        if blocked_result is not None:
            break
    return blocked_result, rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)


def validate_task_optional_fields(task: dict) -> None:
    """Reject malformed optional task fields before launch (gate parity)."""
    branch = task.get("branch")
    if branch is not None and (not isinstance(branch, str) or not branch.strip()):
        raise GoalRejected("optional branch must be a non-empty string")
    for field in ("requester", "origin", "linked_issue", "promoted_from"):
        value = task.get(field)
        if value is not None and (not isinstance(value, str) or not value.strip()):
            raise GoalRejected(f"optional metadata {field} must be a non-empty string")
    for field in ("notify", "notify_targets", "verify_hosts", "verify_units"):
        value = task.get(field)
        if value is None:
            continue
        values = [value] if isinstance(value, str) else value
        if not isinstance(values, list) or not all(
            isinstance(item, str) and item.strip() for item in values
        ):
            raise GoalRejected(
                f"optional {field} must be a non-empty string or list of non-empty strings"
            )
    push = task.get("push")
    if push is not None and not isinstance(push, bool):
        raise GoalRejected("optional push must be a boolean")
    task_acceptance_commands(task)
    timeout_seconds = task.get("timeout_seconds")
    if timeout_seconds is not None:
        if isinstance(timeout_seconds, bool):
            raise GoalRejected("timeout_seconds must be a positive number")
        try:
            timeout_value = float(timeout_seconds)
        except (TypeError, ValueError):
            timeout_value = -1.0
        if not math.isfinite(timeout_value) or timeout_value <= 0:
            raise GoalRejected("timeout_seconds must be a finite positive number")


def task_timeout_seconds(task: dict) -> float:
    raw = task.get("timeout_seconds")
    if raw is None:
        return float(TIMEOUT_SECONDS)
    if isinstance(raw, bool):
        raise GoalRejected("timeout_seconds must be a positive number")
    try:
        value = float(raw)
    except (TypeError, ValueError):
        raise GoalRejected("timeout_seconds must be a positive number") from None
    if not math.isfinite(value) or value <= 0:
        raise GoalRejected("timeout_seconds must be a finite positive number")
    return value


def parse_goal_escape(text: str) -> dict | None:
    stop = re.compile(r"\bGOAL[ \t]+(DONE|BLOCKED)\b", re.IGNORECASE)
    last = None
    for match in stop.finditer(text or ""):
        last = match
    if last is None:
        return None
    spec = re.search(r"(?:^|\n)\s*spec\s*:\s*([0-9a-fA-F]{64})\b", text)
    solution = re.search(r"(?:^|\n)\s*solution\s*:\s*([0-9a-fA-F]{7,40})\b", text)
    return {
        "kind": "done" if last.group(1).upper() == "DONE" else "blocked",
        "spec": spec.group(1).lower() if spec else None,
        "solution": solution.group(1).lower() if solution else None,
    }


def message_text(message: dict) -> str:
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                value = block.get("text")
                if isinstance(value, str):
                    parts.append(value)
        return "\n".join(parts)
    return ""


@dataclass
class GoalRunResult:
    kind: str
    spec_hash: str
    solution: str
    notification: str
    last_assistant_text: str
    events_path: Path


def terminate_process(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        try:
            proc.terminate()
        except ProcessLookupError:
            return
    try:
        proc.wait(timeout=5)
        return
    except subprocess.TimeoutExpired:
        pass
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        try:
            proc.kill()
        except ProcessLookupError:
            return
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass


def write_rpc_event_line(handle, path: Path, raw: str):
    """Append one RPC event line; recover once if another fd close made the
    long-lived event-log descriptor stale (EBADF)."""
    try:
        handle.write(raw + "\n")
        handle.flush()
        return handle
    except ValueError as exc:
        raise GoalRPCError(
            "pi RPC event log write failed: " + sanitize_reason(str(exc))
        ) from exc
    except OSError as exc:
        if exc.errno != errno.EBADF:
            raise GoalRPCError(
                "pi RPC event log write failed: " + sanitize_reason(str(exc))
            ) from exc
        try:
            handle.close()
        except (OSError, ValueError):
            pass
        handle = path.open("a", encoding="utf-8")
        try:
            handle.write(raw + "\n")
            handle.flush()
            return handle
        except (OSError, ValueError) as retry_exc:
            raise GoalRPCError(
                "pi RPC event log write failed: "
                + sanitize_reason(str(retry_exc))
            ) from retry_exc


def run_goal_rpc(
    goal_file: Path,
    context_file: Path,
    expected_spec: str,
    task: dict,
    repo_dir: Path,
    job_dir: Path,
    session_dir: Path,
    timeout: float,
    task_env: dict[str, str] | None = None,
    *,
    thinking: str = "off",
) -> GoalRunResult:
    """Run pi --mode rpc, dispatch /goal @<goal> @<context>, and wait for settle."""
    cmd = [
        PI,
        "--mode",
        "rpc",
        "--approve",
        "--provider",
        "deepseek",
        "--model",
        MODEL,
        "--thinking",
        thinking,
        "--session-dir",
        str(session_dir),
    ]
    events_path = job_dir / "rpc-events.jsonl"
    stderr_path = job_dir / "pi-stderr.log"
    task_id = str(task["id"])
    task_repo = str(task["repo"])
    task_env = dict(task_env or env())
    task_env.update(
        {
            "AGENT_QUEUE_TASK_ID": task_id,
            "AGENT_QUEUE_TASK_PRIORITY": str(task.get("priority") or "P000"),
            "AGENT_QUEUE_TASK_REPO": task_repo,
            "AGENT_QUEUE_PHASE": "segment",
        }
    )
    events_file = events_path.open("w", encoding="utf-8")
    stderr_file = stderr_path.open("w", encoding="utf-8")
    proc: subprocess.Popen | None = None
    try:
        proc = subprocess.Popen(
            cmd,
            cwd=str(repo_dir),
            env=task_env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=stderr_file,
            start_new_session=True,
            bufsize=0,
        )
        assert proc.stdin is not None and proc.stdout is not None

        def send_rpc(payload: dict) -> None:
            try:
                proc.stdin.write(json.dumps(payload).encode("utf-8") + b"\n")
                proc.stdin.flush()
            except (BrokenPipeError, OSError, ValueError) as exc:
                raise GoalRPCError(
                    "pi RPC stdin unavailable: " + sanitize_reason(str(exc))
                ) from exc

        prompt = f"/goal @{goal_file} @{context_file}"
        send_rpc({"id": GOAL_PROMPT_ID, "type": "prompt", "message": prompt})

        deadline = time.monotonic() + float(timeout)
        prompt_response = None
        verified_notification = ""
        last_assistant_text = ""
        settled = False
        stdout_fd = proc.stdout.fileno()

        def handle_line(raw_bytes: bytes) -> None:
            nonlocal prompt_response, verified_notification, last_assistant_text, settled
            nonlocal events_file
            raw = raw_bytes.decode("utf-8", "replace").rstrip("\r\n")
            if not raw:
                return
            events_file = write_rpc_event_line(events_file, events_path, raw)
            try:
                record = json.loads(raw)
            except json.JSONDecodeError:
                return
            if not isinstance(record, dict):
                return
            rtype = record.get("type")
            if rtype == "response" and (
                record.get("id") == GOAL_PROMPT_ID or record.get("command") == "prompt"
            ):
                prompt_response = record
                if not record.get("success", False):
                    raise GoalRPCError(
                        "RPC prompt rejected: "
                        + sanitize_reason(str(record.get("error") or "unknown error"))
                    )
            elif rtype == "agent_start":
                pass
            elif rtype == "agent_settled":
                settled = True
            elif rtype == "message_end":
                msg = record.get("message")
                if isinstance(msg, dict) and msg.get("role") == "assistant":
                    text = message_text(msg)
                    if text.strip():
                        last_assistant_text = text
            elif rtype == "extension_ui_request":
                method = record.get("method")
                if method == "notify":
                    text = str(record.get("message") or "")
                    if (
                        "GOAL DONE proof verified" in text
                        or "GOAL BLOCKED accepted" in text
                    ):
                        verified_notification = text
                elif method in ("select", "confirm", "input", "editor"):
                    response = {
                        "type": "extension_ui_response",
                        "id": record.get("id"),
                    }
                    if method == "confirm":
                        response["confirmed"] = False
                    else:
                        response["cancelled"] = True
                    try:
                        send_rpc(response)
                    except GoalRPCError:
                        pass

        # Read stdout in this same thread with select/os.read. No reader thread
        # competes with close(), so concurrent agents cannot hit EBADF/fd-reuse
        # races when a child keeps the pipe open after timeout/error cleanup.
        buffer = b""
        eof = False
        while not settled:
            while not settled:
                newline = buffer.find(b"\n")
                if newline < 0:
                    break
                line, buffer = buffer[:newline], buffer[newline + 1 :]
                handle_line(line)
            if settled:
                break
            if eof:
                if buffer:
                    handle_line(buffer)
                    buffer = b""
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise GoalTimeoutError(f"goal timed out after {timeout:g}s")
            try:
                ready, _, _ = select.select(
                    [stdout_fd], [], [], min(remaining, 0.2)
                )
            except InterruptedError:
                continue
            if ready:
                try:
                    chunk = os.read(stdout_fd, 65536)
                except OSError as exc:
                    raise GoalRPCError(
                        "pi RPC stdout read failed: "
                        + sanitize_reason(str(exc))
                    ) from exc
                if not chunk:
                    eof = True
                else:
                    buffer += chunk
            elif proc.poll() is not None:
                eof = True

        if not settled:
            terminate_process(proc)
            raise GoalRPCError(
                f"pi RPC exited before goal settled (status {proc.returncode})"
            )
        if prompt_response is None:
            raise GoalRPCError("no RPC prompt response received")
        if not verified_notification:
            raise GoalRPCError(
                "goal extension did not report a verified GOAL DONE/BLOCKED proof"
            )
        proof = parse_goal_escape(last_assistant_text)
        if proof is None:
            raise GoalRPCError("goal settled without a GOAL DONE/BLOCKED proof")
        if proof["spec"] != expected_spec:
            raise GoalRPCError("goal spec hash mismatch")
        kind = "done" if "GOAL DONE" in verified_notification else "blocked"
        if proof["kind"] != kind:
            raise GoalRPCError("verified goal state does not match assistant proof")
        if not proof["solution"]:
            raise GoalRPCError("goal proof has no solution commit")
        match = re.search(
            r"(?:solution commit|blocker record)\s+([0-9a-f]{7,40})\b",
            verified_notification,
            re.IGNORECASE,
        )
        if match:
            notified = match.group(1).lower()
            if not (
                proof["solution"].startswith(notified)
                or notified.startswith(proof["solution"])
            ):
                raise GoalRPCError("verified solution commit does not match proof")
        return GoalRunResult(
            kind=kind,
            spec_hash=expected_spec,
            solution=proof["solution"],
            notification=verified_notification,
            last_assistant_text=last_assistant_text,
            events_path=events_path,
        )
    except GoalTimeoutError:
        if proc is not None:
            terminate_process(proc)
        raise
    finally:
        if proc is not None:
            if proc.stdin is not None:
                try:
                    proc.stdin.close()
                except (OSError, ValueError):
                    pass
            if proc.poll() is None:
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    terminate_process(proc)
            if proc.stdout is not None:
                try:
                    proc.stdout.close()
                except (OSError, ValueError):
                    pass
        for handle in (events_file, stderr_file):
            try:
                handle.close()
            except (OSError, ValueError):
                pass

def queue_file_has_task(path: Path, task_id: str) -> bool:
    data = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(data, dict):
        tasks = data.get("tasks")
        if not isinstance(tasks, list):
            raise RuntimeError("queue file tasks must be a list")
    elif isinstance(data, list):
        tasks = data
    else:
        raise RuntimeError("queue file must be an object or list")
    return any(
        isinstance(task, dict) and task.get("id") == task_id for task in tasks
    )


def remove_queue_task_from_file(path: Path, task_id: str) -> bool:
    data = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(data, dict):
        tasks = data.get("tasks")
        if not isinstance(tasks, list):
            raise RuntimeError("queue file tasks must be a list")
    elif isinstance(data, list):
        tasks = data
        data = None
    else:
        raise RuntimeError("queue file must be an object or list")
    kept = [
        task
        for task in tasks
        if not (isinstance(task, dict) and task.get("id") == task_id)
    ]
    if len(kept) == len(tasks):
        return False
    if data is None:
        out = kept
    else:
        data["tasks"] = kept
        out = data
    fd, tmp_name = tempfile.mkstemp(
        prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent)
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(out, indent=2) + "\n")
            handle.flush()
            os.fsync(handle.fileno())
        try:
            os.chmod(tmp_name, path.stat().st_mode & 0o777)
        except OSError:
            pass
        os.replace(tmp_name, path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return True


def ensure_working_tree_clean(
    repo_dir: Path,
    cfg: GitConfig,
    askpass: Path,
    psk_file: Path,
) -> None:
    p = run_git(
        ["status", "--porcelain"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=psk_file,
    )
    if p.returncode != 0:
        raise RuntimeError(
            f"git status failed: {git_failure_detail(p, cfg) or 'unknown error'}"
        )
    if p.stdout.strip():
        raise RuntimeError("working tree is not clean after goal run")


def rev_parse(
    repo_dir: Path,
    revision: str,
    cfg: GitConfig,
    askpass: Path,
    psk_file: Path,
) -> str:
    p = run_git(
        ["rev-parse", "--verify", revision],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=psk_file,
    )
    if p.returncode != 0:
        raise RuntimeError(
            f"git rev-parse {revision} failed: {git_failure_detail(p, cfg) or 'unknown error'}"
        )
    return p.stdout.strip()


def push_branch(
    repo_dir: Path,
    branch: str,
    cfg: GitConfig,
    askpass: Path,
    *,
    priority: str,
) -> None:
    normalized_priority, number = parse_task_priority({"priority": priority})
    branch = validate_branch_for_priority(number, normalized_priority, branch)
    last: subprocess.CompletedProcess | None = None
    for psk_file in psk_attempts(cfg):
        p = run_git(
            ["push", "origin", f"HEAD:refs/heads/{branch}"],
            cwd=repo_dir,
            cfg=cfg,
            askpass=askpass,
            psk_file=psk_file,
        )
        if p.returncode == 0:
            return
        last = p
    detail = git_failure_detail(last, cfg) if last is not None else "no attempt"
    raise RuntimeError(f"mandatory git push failed: {detail or 'unknown error'}")


def verify_remote_branch_contains(
    repo_dir: Path,
    branch: str,
    commit: str,
    cfg: GitConfig,
    askpass: Path,
) -> None:
    p = run_git_auth(
        [
            "fetch",
            "--quiet",
            "origin",
            f"+refs/heads/{branch}:refs/remotes/origin/{branch}",
        ],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
    )
    if p.returncode != 0:
        raise RuntimeError(
            f"remote branch verification fetch failed: {git_failure_detail(p, cfg) or 'unknown error'}"
        )
    remote_tip = rev_parse(
        repo_dir,
        f"refs/remotes/origin/{branch}",
        cfg,
        askpass,
        cfg.psk_file,
    )
    p = run_git(
        ["merge-base", "--is-ancestor", commit, remote_tip],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    if p.returncode != 0:
        raise RuntimeError(
            f"remote branch {branch} does not contain solution commit {commit}"
        )


def resolve_new_solution_commit(
    repo_dir: Path,
    solution: str,
    base_head: str,
    cfg: GitConfig,
    askpass: Path,
) -> str:
    psk_file = cfg.psk_file
    p = run_git(
        ["rev-parse", "--verify", f"{solution}^{{commit}}"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=psk_file,
    )
    if p.returncode != 0:
        raise GoalRPCError(f"solution commit {solution} is not in the goal repository")
    full = p.stdout.strip()
    if full == base_head:
        raise GoalRPCError("solution commit is the pre-run base commit, not new work")
    p = run_git(
        ["merge-base", "--is-ancestor", full, base_head],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=psk_file,
    )
    if p.returncode == 0:
        raise GoalRPCError("solution commit predates this run")
    p = run_git(
        ["merge-base", "--is-ancestor", full, "HEAD"],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=psk_file,
    )
    if p.returncode != 0:
        raise GoalRPCError("solution commit is not reachable from the current branch")
    p = run_git(
        ["show", "--name-only", "--format=", full],
        cwd=repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=psk_file,
    )
    if p.returncode != 0 or not p.stdout.strip():
        raise GoalRPCError("solution commit changes no files")
    return full


def consume_queue_entry(
    task_id: str,
    queue_repo_dir: Path,
    branch: str,
    cfg: GitConfig,
    askpass: Path,
    *,
    required: bool,
    queue_path: str = QUEUE_PATH,
) -> str | None:
    queue_file = queue_repo_dir / queue_path
    if not queue_file.is_file():
        if required:
            raise RuntimeError(f"queue file {queue_path} missing from target repo")
        return None
    if not remove_queue_task_from_file(queue_file, task_id):
        if required:
            raise RuntimeError(f"queue task {task_id} was already consumed")
        return None
    p = run_git(
        ["add", "--", queue_path],
        cwd=queue_repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    if p.returncode != 0:
        raise RuntimeError(
            f"git add queue failed: {git_failure_detail(p, cfg) or 'unknown error'}"
        )
    p = run_git(
        ["commit", "-m", f"chore(agent-queue): consume {task_id}"],
        cwd=queue_repo_dir,
        cfg=cfg,
        askpass=askpass,
        psk_file=cfg.psk_file,
    )
    if p.returncode != 0:
        raise RuntimeError(
            f"git commit queue consumption failed: {git_failure_detail(p, cfg) or 'unknown error'}"
        )
    # Queue bookkeeping is pushed to the queue's own branch (main/testing),
    # under that queue branch's push policy, never onto a task's preprod branch.
    queue_priority = "P200" if is_testing_branch(branch) else "P000"
    push_branch(queue_repo_dir, branch, cfg, askpass, priority=queue_priority)
    commit = rev_parse(queue_repo_dir, "HEAD", cfg, askpass, cfg.psk_file)
    verify_remote_branch_contains(queue_repo_dir, branch, commit, cfg, askpass)
    return commit


def claim_trigger_file(
    goals_dir: Path | None = None,
) -> tuple[dict, Path, Path, Path] | None:
    goals_dir = goals_dir or GOALS_DIR
    if not goals_dir.is_dir():
        return None
    for entry in sorted(goals_dir.iterdir()):
        if entry.name.startswith(".") or not entry.is_file():
            continue
        try:
            raw = entry.read_text(encoding="utf-8")
        except FileNotFoundError:
            continue
        task: dict | None = None
        try:
            obj = json.loads(raw)
            if isinstance(obj, dict) and isinstance(obj.get("task"), dict) and "id" not in obj:
                candidate = obj["task"]
            elif isinstance(obj, dict):
                candidate = obj
            else:
                candidate = None
            if isinstance(candidate, dict) and task_is_valid(candidate):
                task = candidate
        except (json.JSONDecodeError, OSError):
            task = None
        stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
        if task is None:
            rejected = STATE_DIR / "jobs" / f"rejected-trigger-{stamp}"
            rejected.mkdir(parents=True, exist_ok=True)
            archive = rejected / entry.name
            try:
                os.replace(entry, archive)
            except FileNotFoundError:
                continue
            except OSError:
                try:
                    entry.unlink()
                except FileNotFoundError:
                    pass
                archive.write_text(raw, encoding="utf-8")
            (rejected / "rejection.log").write_text(
                f"[{now()}] rejected malformed trigger {entry.name}\n",
                encoding="utf-8",
            )
            continue
        task_id = str(task["id"])
        job_dir = STATE_DIR / "jobs" / f"{task_id}-{int(time.time())}"
        job_dir.mkdir(parents=True, exist_ok=True)
        archive = job_dir / f"trigger-{entry.name}"
        try:
            os.replace(entry, archive)
        except FileNotFoundError:
            continue
        except OSError:
            try:
                entry.unlink()
            except FileNotFoundError:
                continue
            archive.write_text(raw, encoding="utf-8")
        if entry.exists():
            entry.unlink(missing_ok=True)
        return task, job_dir, entry, archive
    return None


def cleanup_consumed_trigger(
    goals_dir: Path,
    source_path: Path | None,
    archive_path: Path | None,
) -> None:
    if source_path is None:
        return
    try:
        if archive_path is None or not archive_path.exists():
            return
        if not source_path.exists():
            return
        # Only remove the original file if it is the archived inode; a fresh
        # trigger reusing the same filename is pending work and must stay.
        if os.path.samefile(source_path, archive_path):
            source_path.unlink()
    except (FileNotFoundError, OSError):
        return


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
        "AGENT_QUEUE_GIT_USER": (
            "x-access-token" if cfg.github else (REPO.partition("/")[0] or "agent")
        ),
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
    cmd = ["git", *args]
    timeout = GIT_COMMAND_TIMEOUT_SECONDS
    proc = subprocess.Popen(
        cmd,
        cwd=str(cwd) if cwd else None,
        env=e,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            try:
                proc.kill()
            except ProcessLookupError:
                pass
        try:
            out, err = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            out, err = "", ""
        detail = f"git {' '.join(args)} timed out after {timeout:g}s"
        return subprocess.CompletedProcess(
            cmd, 124, out or "", ((err or "") + "\n" + detail).strip()
        )
    return subprocess.CompletedProcess(cmd, proc.returncode, out or "", err or "")


def git_failure_detail(proc: subprocess.CompletedProcess, cfg: GitConfig) -> str:
    return sanitize_output((proc.stderr or "") + (proc.stdout or ""), cfg)


def psk_attempts(cfg: GitConfig) -> list[Path]:
    attempts = [cfg.psk_file]
    if cfg.previous_psk and cfg.previous_psk_file and cfg.previous_psk_file != cfg.psk_file:
        attempts.append(cfg.previous_psk_file)
    return attempts


def run_git_auth(
    args: list[str],
    *,
    cwd: Path | None,
    cfg: GitConfig,
    askpass: Path,
) -> subprocess.CompletedProcess:
    """Run a remote git command, falling back to the previous PSK in grace."""
    last: subprocess.CompletedProcess | None = None
    for psk_file in psk_attempts(cfg):
        proc = run_git(
            args, cwd=cwd, cfg=cfg, askpass=askpass, psk_file=psk_file
        )
        if proc.returncode == 0:
            return proc
        last = proc
    assert last is not None
    return last


def ensure_clean_repo(
    task_repo: str,
    dest: Path,
    branch: str,
    cfg: GitConfig,
    askpass: Path,
    *,
    fallback_branch: str | None = None,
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
    # Task branches (preprod/task branch for P100-P199, testing for
    # P200-P999) may not exist yet: create them locally from the fallback
    # branch (main, or the queue branch holding the queue).
    base_branch = fallback_branch or BRANCH
    if branch != base_branch:
        for psk_file in psk_attempts(cfg):
            p = run_git(
                ["clone", "--depth", "1", "--branch", base_branch, placeholder, str(dest)],
                cwd=dest.parent,
                cfg=cfg,
                askpass=askpass,
                psk_file=psk_file,
            )
            if p.returncode != 0:
                last = p
                if dest.exists():
                    shutil.rmtree(dest, ignore_errors=True)
                continue
            p = run_git(
                ["checkout", "-b", branch],
                cwd=dest,
                cfg=cfg,
                askpass=askpass,
                psk_file=psk_file,
            )
            if p.returncode == 0:
                return
            last = p
            shutil.rmtree(dest, ignore_errors=True)
    detail = git_failure_detail(last, cfg) if last is not None else "no attempt"
    raise InternalGitError(f"internal git clone failed: {detail or 'unknown error'}")


def load_state() -> dict:
    with STATE_LOCK:
        if STATE_FILE.is_file():
            try:
                data = json.loads(STATE_FILE.read_text())
                if isinstance(data, dict):
                    data.setdefault("tasks", {})
                    data.setdefault("notifications", {})
                    data.setdefault("seen_tasks", {})
                    return data
            except json.JSONDecodeError:
                pass
        return {"tasks": {}, "notifications": {}, "seen_tasks": {}}


def save_state(state: dict) -> None:
    with STATE_LOCK:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        tmp = STATE_FILE.with_name(
            f".{STATE_FILE.name}.{os.getpid()}.{threading.get_ident()}.tmp"
        )
        tmp.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n")
        tmp.replace(STATE_FILE)


def poll_queue(state: dict) -> list[dict] | None:
    try:
        result = read_queue()
        testing_result: list[dict] = []
        try:
            testing_result = read_testing_queue()
            with STATE_LOCK:
                state["testing_queue"] = {"status": "ok", "at": now()}
        except (InternalGitError, RuntimeError) as exc:
            reason = sanitize_reason(str(exc)) or "testing queue unavailable"
            print(
                f"[{now()}] testing queue unavailable (keeping main queue): {reason}",
                file=sys.stderr,
                flush=True,
            )
            with STATE_LOCK:
                state["testing_queue"] = {
                    "status": "blocked",
                    "reason": reason,
                    "at": now(),
                }
        combined: list[dict] = []
        seen: set[object] = set()
        for task in result + testing_result:
            tid = task.get("id")
            key = tid if isinstance(tid, str) else id(task)
            if key in seen:
                continue
            seen.add(key)
            combined.append(task)
        for task in combined:
            with STATE_LOCK:
                notify_task_band_event(task, state)
        with STATE_LOCK:
            state["endpoint"] = {"status": "ok", "at": now()}
        save_state(state)
        return combined
    except (InternalGitError, RuntimeError) as exc:
        reason = sanitize_reason(str(exc)) or "queue endpoint unavailable"
        print(
            f"[{now()}] queue endpoint unavailable (retrying): {reason}",
            file=sys.stderr,
            flush=True,
        )
        with STATE_LOCK:
            state["endpoint"] = {"status": "blocked", "reason": reason, "at": now()}
        save_state(state)
        return None


class WildcardFailure(RuntimeError):
    """A wildcard-repo expansion failed; the queue entry stays queued."""


def validate_repo_spec(repo: object) -> str:
    if not isinstance(repo, str) or not repo.strip() or repo != repo.strip():
        raise GoalRejected("task repo must be a non-empty repository name or glob pattern")
    if REPO_RE.match(repo):
        return "exact"
    # A bare `*` or any `*` not inside a `prefix*suffix` name is rejected;
    # prefix*suffix allows an empty suffix (`network-*`), never an empty prefix.
    parts = repo.split("*")
    if (
        len(parts) != 2
        or not GLOB_PART_RE.match(parts[0])
        or (parts[1] and not GLOB_PART_RE.match(parts[1]))
    ):
        raise GoalRejected(
            f"repo pattern {repo!r} is not a valid glob (use name or prefix*suffix)"
        )
    return "glob"


def is_wildcard_repo(repo: object) -> bool:
    return validate_repo_spec(repo) == "glob"


def glob_repo_names(pattern: str, names: list[str]) -> list[str]:
    return sorted(name for name in names if fnmatch.fnmatchcase(name, pattern))


def github_owner_token() -> str:
    """Load the GitHub owner API token from the existing gh-token secret.
    Discovery must use the gh token even when the canonical internal forge
    endpoint is configured (its PSK is not a GitHub credential)."""
    return read_secret_file(GH_TOKEN_FILE, "GitHub token")


def github_owner_repos(cfg: GitConfig, owner: str) -> list[dict]:
    """List every repo of the GitHub owner with the existing gh token."""
    token = github_owner_token()
    url = (
        f"{GITHUB_API_URL}/users/{urlparse.quote(owner, safe='')}/repos"
        "?per_page=100&type=owner"
    )
    repos: list[dict] = []
    pages = 0
    while url:
        pages += 1
        if pages > 50:
            raise InternalGitError("GitHub repository listing exceeded 50 pages")
        request = urlrequest.Request(
            url,
            headers={
                "Authorization": f"Bearer {token}",
                "Accept": "application/vnd.github+json",
                "User-Agent": "s-agents-agent-queue",
            },
        )
        try:
            with urlrequest.urlopen(request, timeout=ENDPOINT_TIMEOUT_SECONDS) as response:
                body = response.read()
                link = response.headers.get("Link", "")
        except urlerror.HTTPError as exc:
            raise InternalGitError(
                f"GitHub repository listing returned HTTP {exc.code}"
            ) from None
        except (urlerror.URLError, TimeoutError, OSError) as exc:
            raise InternalGitError("GitHub repository listing unreachable") from None
        try:
            data = json.loads(body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            raise InternalGitError("GitHub repository listing is not valid JSON") from None
        if not isinstance(data, list):
            raise InternalGitError("GitHub repository listing is not a list")
        repos.extend(item for item in data if isinstance(item, dict))
        url = ""
        for part in link.split(","):
            match = re.search(r'<([^>]+)>;\s*rel="next"', part)
            if match:
                url = match.group(1)
                break
    return repos


def discover_glob_repos(pattern: str, cfg: GitConfig, owner: str) -> tuple[list[str], list[dict]]:
    """Return (public matching repo names, metadata-only index). Private repos
    are excluded BEFORE any metadata indexing and are never cloned or touched."""
    listed = github_owner_repos(cfg, owner)
    public: list[dict] = []
    excluded_private: list[str] = []
    unrelated: list[str] = []
    for item in listed:
        name = item.get("name")
        if not isinstance(name, str) or not REPO_RE.match(name):
            continue
        if not fnmatch.fnmatchcase(name, pattern):
            unrelated.append(name)
            continue
        if item.get("private") is not False:
            excluded_private.append(name)
            continue
        public.append(item)
    public_names = sorted(str(item["name"]) for item in public)
    index = {
        "pattern": pattern,
        "owner": owner,
        "repos": [index_repo_metadata(pattern, item) for item in public],
        "excluded_private": sorted(excluded_private),
        "unrelated": sorted(unrelated),
    }
    return public_names, index


MIRROR_TOP_FILES = 40
MIRROR_SOURCE_FILES = ("README.md", "AGENTS.md")


def index_repo_metadata(pattern: str, item: dict) -> dict:
    name = str(item.get("name"))
    default_branch = item.get("default_branch")
    return {
        "pattern": pattern,
        "name": name,
        "default_branch": default_branch if isinstance(default_branch, str) else "main",
        "description": str(item.get("description") or "")[:500],
        "topics": [str(t) for t in (item.get("topics") or []) if isinstance(t, str)][:20],
        "language": str(item.get("language") or ""),
        "archived": bool(item.get("archived", False)),
        "fork": bool(item.get("fork", False)),
        "updated_at": str(item.get("updated_at") or ""),
        "pushed_at": str(item.get("pushed_at") or ""),
        "files": {},
        "top_level_files": [],
    }


def mirror_index_sources(mirror_root: Path, name: str, entry: dict) -> None:
    """Index README/AGENTS and top-level file names from the local mirror."""
    repo_dir = mirror_root / name
    if not (repo_dir / ".git").exists():
        return
    try:
        names = sorted(
            child.name
            for child in repo_dir.iterdir()
            if not child.name.startswith(".")
        )
    except OSError:
        return
    entry["top_level_files"] = names[:MIRROR_TOP_FILES]
    for rel in MIRROR_SOURCE_FILES:
        try:
            text = (repo_dir / rel).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        entry["files"][rel] = text[:8000]


def select_repos_with_llm(
    pattern: str,
    index: dict,
    task: dict,
    job_dir: Path,
    task_env: dict[str, str],
    timeout: float,
    *,
    thinking: str,
) -> dict:
    """Read-only LLM repo-index phase. Returns repo-selection.json content.
    Fails closed on empty/unknown/private/duplicate selections."""
    public_names = sorted(str(entry["name"]) for entry in index.get("repos", []))
    private_names = set(index.get("excluded_private") or [])
    prompt = (
        "You are the READ-ONLY repo-index selection agent for the agent queue. "
        f"Current thinking level is `{thinking}`. Do not modify, clone or commit anything. "
        f"The task repository spec is the glob pattern `{pattern}`. Below is the "
        "metadata index of public repositories matching it (with local mirror "
        "README/AGENTS/top-level files). Select ONLY the public candidates that are "
        "relevant to the task and acceptance; unrelated repositories must be excluded. "
        "Return ONLY JSON: "
        '{"selected_repos": ["repo-name", ...], "reason": "..."}\n\n'
        "## Repo index\n"
        + json.dumps(index, indent=2, sort_keys=True)[:60000]
        + "\n\n## Task\n"
        + str(task.get("task") or "")
        + "\n\n## Acceptance\n"
        + str(task.get("acceptance") or "")
    )
    output = run_pi_once(
        "repo-index",
        prompt,
        job_dir,
        job_dir,
        thinking=thinking,
        timeout=min(timeout, ONE_SHOT_TIMEOUT_SECONDS),
        tools="read,grep,find,ls",
        task_env=task_env,
    )
    obj = extract_json_object(output)
    if not isinstance(obj, dict):
        raise WildcardFailure("repo-index returned invalid JSON")
    raw = obj.get("selected_repos")
    if not isinstance(raw, list):
        raise WildcardFailure("repo-selection rejected: missing selected_repos list")
    selected: list[str] = []
    for name in raw:
        if not isinstance(name, str) or not name:
            raise WildcardFailure("repo-selection rejected: non-string repo name")
        if name in private_names:
            raise WildcardFailure(
                f"repo-selection rejected: private repo {name!r} selected"
            )
        if name not in public_names:
            raise WildcardFailure(
                f"repo-selection rejected: unknown repo {name!r}"
            )
        if name in selected:
            raise WildcardFailure(f"repo-selection rejected: duplicate repo {name!r}")
        selected.append(name)
    if not selected:
        raise WildcardFailure("repo-selection rejected: empty selection")
    selection = {
        "ok": True,
        "pattern": pattern,
        "selected_repos": selected,
        "reason": sanitize_reason(str(obj.get("reason") or "")),
        "candidates": public_names,
        "at": now(),
    }
    (job_dir / "repo-selection.json").write_text(
        json.dumps(selection, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    return selection


def wildcard_repo_branch(task: dict, branch: str, repo_name: str) -> str:
    """Each selected repo gets its own branch/tip: the task branch itself for
    testing; a per-repo branch for P100-P199 preprod branches; main for
    P000-P099 direct-main pushes; explicit non-default branches are shared only
    by repos that carry the queue, never by unrelated selections."""
    if is_testing_branch(branch):
        return branch
    if is_protected_main_branch(branch):
        return branch
    return f"{branch}-{repo_name}"


def run_wildcard_task(
    task: dict,
    state: dict,
    *,
    job_dir: Path | None = None,
    from_queue: bool = True,
    trigger_source: Path | None = None,
    trigger_archive: Path | None = None,
    goals_dir: Path | None = None,
) -> None:
    task_id = task["id"]
    pattern = str(task["repo"])
    base_job_dir = job_dir or (STATE_DIR / "jobs" / f"{task_id}-{int(time.time())}")
    base_job_dir.mkdir(parents=True, exist_ok=True)
    log_path = base_job_dir / "worker.log"
    repo_dir = base_job_dir / "repo"
    session_dir = STATE_DIR / "sessions"
    session_dir.mkdir(parents=True, exist_ok=True)
    with STATE_LOCK:
        state["tasks"][task_id] = {
            "status": "running",
            "started_at": now(),
            "repo": pattern,
            "job_dir": str(base_job_dir),
        }
    save_state(state)
    with log_path.open("a", encoding="utf-8") as log:
        log.write(f"[{now()}] starting wildcard task {task_id} repo {pattern}\n")
        log.flush()
        try:
            priority, branch = validate_task_push_policy(task)
            validate_task_optional_fields(task)
            validate_goal_task(task)
            priority_number = int(priority[1:])
            metadata = task_metadata(task)
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {"priority": priority, "branch": branch, **metadata}
                )
                notify_task_band_event(task, state)
            queue_path = TESTING_QUEUE_PATH if priority_number >= 200 else QUEUE_PATH
            queue_branch = TESTING_BRANCH if priority_number >= 200 else BRANCH
            cfg = load_git_config()
            askpass = write_askpass(base_job_dir)
            owner, _ = split_repo(REPO)
            queue_repo_name = REPO.partition("/")[2] or "nixos"
            queue_repo_dir = base_job_dir / "queue-repo"
            if from_queue:
                # P100 preprod-only queues may live on the task branch without a
                # main branch: clone the branch that holds the queue.
                ensure_clean_repo(
                    queue_repo_name,
                    queue_repo_dir,
                    queue_branch,
                    cfg,
                    askpass,
                    fallback_branch=(
                        queue_branch
                        if priority_number >= 100 and queue_branch != BRANCH
                        else BRANCH
                    ),
                )
                queue_file = queue_repo_dir / queue_path
                if not queue_file.is_file():
                    raise RuntimeError(
                        f"queue file {queue_path} missing from target repo"
                    )
                if not queue_file_has_task(queue_file, task_id):
                    raise RuntimeError(
                        f"queue task {task_id} was already consumed"
                    )
            public_names, index = discover_glob_repos(pattern, cfg, owner)
            mirror_root = Path(
                os.environ.get("AGENT_QUEUE_MIRROR_ROOT", str(HOME / "github"))
            )
            for entry in index["repos"]:
                mirror_index_sources(mirror_root, str(entry["name"]), entry)
            (base_job_dir / "repo-index.json").write_text(
                json.dumps(index, indent=2, sort_keys=True) + "\n",
                encoding="utf-8",
            )
            log.write(
                f"[{now()}] repo-index: pattern={pattern} public_matching="
                f"{','.join(public_names) or '-'} private_excluded="
                f"{','.join(index['excluded_private']) or '-'}\n"
            )
            log.flush()
            if not public_names:
                raise WildcardFailure(
                    f"pattern {pattern!r} matched no public repositories"
                )
            task_env = env()
            task_env.update(git_env(cfg, askpass, cfg.psk_file))
            timeout = task_timeout_seconds(task)
            selection = select_repos_with_llm(
                pattern,
                index,
                task,
                base_job_dir,
                task_env,
                timeout,
                thinking=THINKING_LADDER[0],
            )
            selected = list(selection["selected_repos"])
            with STATE_LOCK:
                state["tasks"][task_id]["selected_repos"] = selected
                state["tasks"][task_id]["repo_selection"] = str(
                    base_job_dir / "repo-selection.json"
                )
            log.write(
                f"[{now()}] repo-selection: selected={','.join(selected)}\n"
            )
            log.flush()
            results: dict[str, dict] = {}
            repo_commits: dict[str, str] = {}
            all_ok = True
            for repo_name in selected:
                repo_job_dir = base_job_dir / "repos" / repo_name
                repo_job_dir.mkdir(parents=True, exist_ok=True)
                repo_branch = wildcard_repo_branch(task, branch, repo_name)
                child = dict(task)
                child["id"] = f"{task_id}--{repo_name}"
                child["repo"] = repo_name
                child["branch"] = repo_branch
                with STATE_LOCK:
                    state["tasks"][child["id"]] = {
                        "status": "running",
                        "parent_task": task_id,
                        "repo": repo_name,
                        "job_dir": str(repo_job_dir),
                    }
                run_task_in_repo(
                    child,
                    state,
                    job_dir=repo_job_dir,
                    from_queue=False,
                )
                with STATE_LOCK:
                    child_entry = dict(
                        state["tasks"].get(f"{task_id}--{repo_name}", {})
                    )
                child_ok = child_entry.get("status") == "done"
                results[repo_name] = {
                    "ok": child_ok,
                    "branch": repo_branch,
                    "commit": child_entry.get("commit"),
                    "status": child_entry.get("status"),
                    "error": child_entry.get("error"),
                    "job_dir": str(repo_job_dir),
                }
                if child_ok and isinstance(child_entry.get("commit"), str):
                    repo_commits[repo_name] = child_entry["commit"]
                else:
                    all_ok = False
                    log.write(
                        f"[{now()}] repo {repo_name} failed on branch {repo_branch}: "
                        f"{sanitize_reason(str(child_entry.get('error') or 'unknown error'))}\n"
                    )
                    log.flush()
            with STATE_LOCK:
                state["tasks"][task_id]["repo_commits"] = repo_commits
                state["tasks"][task_id]["repo_results"] = results
            if not all_ok:
                failing = [name for name in selected if not results[name]["ok"]]
                raise WildcardFailure(
                    "wildcard repo(s) failed: " + ", ".join(failing)
                )
            with GIT_REMOTE_LOCK:
                ensure_clean_repo(
                    queue_repo_name,
                    queue_repo_dir,
                    queue_branch,
                    cfg,
                    askpass,
                    fallback_branch=(
                        queue_branch
                        if priority_number >= 100 and queue_branch != BRANCH
                        else BRANCH
                    ),
                )
                consumed = consume_queue_entry(
                    task_id,
                    queue_repo_dir,
                    queue_branch,
                    cfg,
                    askpass,
                    required=from_queue,
                    queue_path=queue_path,
                )
                if consumed is not None:
                    log.write(f"[{now()}] consumed task {task_id}\n")
                    log.flush()
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {
                        "status": "done",
                        "finished_at": now(),
                        "exit_code": 0,
                        "commit": repo_commits.get(selected[0]),
                        "rpc_verified": True,
                        "selected_repos": selected,
                        "repo_commits": repo_commits,
                        "queue_retained": False,
                    }
                )
            log.write(
                f"[{now()}] task done repos={','.join(selected)} "
                f"commits={json.dumps(repo_commits, sort_keys=True)}\n"
            )
            log.flush()
        except (PushPolicyError, GoalRejected) as exc:
            reason = sanitize_reason(str(exc))
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {
                        "status": "failed",
                        "finished_at": now(),
                        "error": reason,
                        "queue_retained": bool(from_queue),
                    }
                )
            log.write(f"[{now()}] rejected: {reason}\n")
        except Exception as exc:
            reason = sanitize_reason(str(exc)) or type(exc).__name__
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {
                        "status": "failed",
                        "finished_at": now(),
                        "error": reason[:1000],
                        "queue_retained": bool(from_queue),
                    }
                )
            log.write(f"[{now()}] task failed: {reason}\n")
        finally:
            if trigger_source is not None:
                cleanup_consumed_trigger(
                    goals_dir or GOALS_DIR,
                    trigger_source,
                    trigger_archive,
                )
            save_state(state)


def run_task_in_repo(
    task: dict,
    state: dict,
    *,
    job_dir: Path | None = None,
    from_queue: bool = True,
    trigger_source: Path | None = None,
    trigger_archive: Path | None = None,
    goals_dir: Path | None = None,
) -> None:
    task_id = task["id"]
    task_repo = task["repo"]
    started = now()
    if job_dir is None:
        job_dir = STATE_DIR / "jobs" / f"{task_id}-{int(time.time())}"
    job_dir.mkdir(parents=True, exist_ok=True)
    log_path = job_dir / "worker.log"
    repo_dir = job_dir / "repo"
    session_dir = STATE_DIR / "sessions"
    session_dir.mkdir(parents=True, exist_ok=True)

    with STATE_LOCK:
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
            priority, branch = validate_task_push_policy(task)
            validate_task_optional_fields(task)
            priority_number = int(priority[1:])
            metadata = task_metadata(task)
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {"priority": priority, "branch": branch, **metadata}
                )
                notify_task_band_event(task, state)
            queue_path = (
                TESTING_QUEUE_PATH if priority_number >= 200 else QUEUE_PATH
            )
            cfg = load_git_config()
            askpass = write_askpass(job_dir)
            # The queue entry is NOT removed until the task has passed its test
            # gates. Check that it still exists before launching any work so a
            # consumed/accepted task cannot be launched twice.
            queue_branch = TESTING_BRANCH if priority_number >= 200 else BRANCH
            queue_repo_name = REPO.partition("/")[2] or task_repo
            queue_repo_dir = job_dir / "queue-repo"
            # Queue tasks carry the mandatory P0 docs in the queue checkout.
            # Trigger tasks for a non-queue repository need that checkout too,
            # otherwise the fresh repo checkout fails the mandatory-doc gate.
            if from_queue or task_repo != queue_repo_name:
                ensure_clean_repo(
                    queue_repo_name, queue_repo_dir, queue_branch, cfg, askpass
                )
            if from_queue:
                queue_file = queue_repo_dir / queue_path
                if not queue_file.is_file():
                    raise RuntimeError(
                        f"queue file {queue_path} missing from target repo"
                    )
                if not queue_file_has_task(queue_file, task_id):
                    raise RuntimeError(
                        f"queue task {task_id} was already consumed"
                    )
            ensure_clean_repo(task_repo, repo_dir, branch, cfg, askpass)

            goal_path, goal_text, _goal_sha = write_goal_file(job_dir, task)
            doc_fallbacks = load_main_doc_fallbacks(
                repo_dir, branch, cfg, askpass
            )
            if queue_repo_dir.is_dir():
                queue_branch = (
                    TESTING_BRANCH if priority_number >= 200 else BRANCH
                )
                queue_missing = {
                    rel
                    for rel in P0_MANDATORY_DOCS
                    if rel not in doc_fallbacks
                }
                if queue_missing:
                    doc_fallbacks.update(
                        read_available_docs(queue_repo_dir)
                    )
                if queue_missing - set(doc_fallbacks):
                    doc_fallbacks.update(
                        load_main_doc_fallbacks(
                            queue_repo_dir, queue_branch, cfg, askpass
                        )
                    )
            if doc_fallbacks:
                log.write(
                    f"[{now()}] mandatory doc fallback loaded for missing "
                    f"doc(s) in task checkout ({task_repo}@{branch}): "
                    + ",".join(sorted(doc_fallbacks))
                    + "\n"
                )
                log.flush()
            context_path, context_text, context_docs = write_p0_context(
                job_dir, repo_dir, fallbacks=doc_fallbacks
            )
            spec_hash = hashlib.sha256(
                (goal_text + context_text).encode("utf-8")
            ).hexdigest()
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {
                        "goal_file": str(goal_path),
                        "context_file": str(context_path),
                        "context_docs": context_docs,
                        "spec_hash": spec_hash,
                    }
                )
            timeout = task_timeout_seconds(task)
            log.write(
                f"[{now()}] goal file {goal_path} context file {context_path} "
                f"docs={','.join(str(d['path']) for d in context_docs)} "
                f"spec={spec_hash} timeout={timeout:g}s\n"
            )
            log.flush()

            ladder = list(THINKING_LADDER)
            blocked_result: GoalRunResult | None = None
            solution: str | None = None
            postcheck: dict | None = None
            validation: dict | None = None
            checks: dict | None = None
            feedback = ""
            last_error: Exception | None = None
            skip_level: str | None = None
            for attempt_index, attempt_level in enumerate(ladder):
                if skip_level == attempt_level:
                    log.write(
                        f"[{now()}] skipping duplicate level={attempt_level} "
                        "attempt after deterministic check failure\n"
                    )
                    log.flush()
                    continue
                attempt_job_dir = (
                    job_dir if attempt_index == 0
                    else job_dir / f"attempt-{attempt_index + 1}"
                )
                attempt_job_dir.mkdir(parents=True, exist_ok=True)
                if attempt_index > 0:
                    ensure_clean_repo(task_repo, repo_dir, branch, cfg, askpass)
                base_head = rev_parse(repo_dir, "HEAD", cfg, askpass, cfg.psk_file)
                task_env = env()
                task_env.update(git_env(cfg, askpass, cfg.psk_file))
                try:
                    log.write(
                        f"[{now()}] attempt {attempt_index + 1}/{len(ladder)} "
                        f"level={attempt_level} translate/segment with model={MODEL}\n"
                    )
                    log.flush()
                    segments = translate_task_segments(
                        task,
                        goal_text,
                        context_text,
                        repo_dir,
                        attempt_job_dir,
                        timeout,
                        task_env=task_env,
                        thinking=attempt_level,
                        feedback=feedback,
                        attempt=attempt_index + 1,
                    )
                    with STATE_LOCK:
                        state["tasks"][task_id].update(
                            {
                                "segments": [seg["id"] for seg in segments],
                                "segment_count": len(segments),
                                "attempts": attempt_index + 1,
                                "last_thinking": attempt_level,
                            }
                        )
                    log.write(
                        f"[{now()}] segmented into {len(segments)} item(s): "
                        + ",".join(
                            f"{seg['id']}:{clamp_thinking_level(seg.get('thinking'), attempt_level)}"
                            for seg in segments
                        )
                        + "\n"
                    )
                    log.flush()
                    blocked_result, solution = run_segments(
                        task,
                        segments,
                        repo_dir,
                        context_path,
                        context_text,
                        attempt_job_dir,
                        timeout,
                        task_env,
                        cfg,
                        askpass,
                        log,
                        planner_level=attempt_level,
                    )
                    if blocked_result is None:
                        solution = repair_python_parse_errors(
                            task,
                            goal_text,
                            repo_dir,
                            base_head,
                            solution,
                            attempt_job_dir,
                            timeout,
                            task_env,
                            cfg,
                            askpass,
                            log,
                        )
                        selfcheck_file = attempt_job_dir / "parse-selfcheck.json"
                        if selfcheck_file.is_file():
                            with STATE_LOCK:
                                state["tasks"][task_id]["parse_selfcheck"] = str(
                                    selfcheck_file
                                )
                                state["tasks"][task_id]["escape_hatch"] = True
                        checks = run_deterministic_checks(
                            task,
                            repo_dir,
                            base_head,
                            solution,
                            attempt_job_dir,
                            timeout,
                            cfg,
                            askpass,
                            log,
                        )
                        checks["acceptance"] = run_acceptance_checks(
                            task,
                            repo_dir,
                            checks,
                            attempt_job_dir,
                            timeout,
                            cfg,
                        )
                        checks["ok"] = checks["ok"] and checks["acceptance"]["ok"]
                        (attempt_job_dir / "checks.json").write_text(
                            json.dumps(checks, indent=2, sort_keys=True) + "\n",
                            encoding="utf-8",
                        )
                        if not checks["acceptance"]["ok"]:
                            log.write(
                                f"[{now()}] acceptance checks failed: "
                                + ", ".join(
                                    str(item.get("name"))
                                    for item in checks["acceptance"]["checks"]
                                    if not item.get("ok")
                                )
                                + "\n"
                            )
                            log.flush()
                        if not checks["ok"]:
                            solution, _repair_info = repair_deterministic_checks(
                                task,
                                goal_text,
                                repo_dir,
                                base_head,
                                solution,
                                checks,
                                attempt_job_dir,
                                timeout,
                                task_env,
                                cfg,
                                askpass,
                                log,
                                thinking=attempt_level,
                            )
                            checks = run_deterministic_checks(
                                task,
                                repo_dir,
                                base_head,
                                solution,
                                attempt_job_dir,
                                timeout,
                                cfg,
                                askpass,
                                log,
                            )
                            checks["acceptance"] = run_acceptance_checks(
                                task,
                                repo_dir,
                                checks,
                                attempt_job_dir,
                                timeout,
                                cfg,
                            )
                            checks["ok"] = (
                                checks["ok"] and checks["acceptance"]["ok"]
                            )
                            (attempt_job_dir / "checks.json").write_text(
                                json.dumps(checks, indent=2, sort_keys=True)
                                + "\n",
                                encoding="utf-8",
                            )
                            if not checks["ok"]:
                                raise DeterministicCheckError(
                                    "deterministic check failed: "
                                    + format_failed_checks(checks, limit=1200)
                                )
                        with STATE_LOCK:
                            state["tasks"][task_id]["checks"] = {
                                "ok": checks["ok"],
                                "path": str(attempt_job_dir / "checks.json"),
                                "count": len(checks.get("checks", [])),
                            }
                        log.write(
                            f"[{now()}] post-check with model={MODEL} "
                            f"thinking={attempt_level}\n"
                        )
                        log.flush()
                        postcheck = run_post_check(
                            task,
                            goal_text,
                            repo_dir,
                            base_head,
                            solution,
                            attempt_job_dir,
                            timeout,
                            task_env,
                            cfg,
                            askpass,
                            thinking=attempt_level,
                            checks=checks,
                        )
                        with STATE_LOCK:
                            state["tasks"][task_id]["postcheck"] = postcheck
                        # Pre-prod validation runs before EVERY push, for
                        # every priority band and regardless of
                        # postcheck.needs_validation.
                        log.write(
                            f"[{now()}] pre-prod validation with model={MODEL} "
                            f"thinking={attempt_level}\n"
                        )
                        log.flush()
                        validation = run_preprod_validation(
                            task,
                            goal_text,
                            postcheck,
                            repo_dir,
                            attempt_job_dir,
                            timeout,
                            task_env,
                            thinking=attempt_level,
                            checks=checks,
                        )
                        with STATE_LOCK:
                            state["tasks"][task_id]["validation"] = validation
                    last_error = None
                    break
                except DeterministicCheckError as exc:
                    last_error = exc
                    reason = sanitize_reason(str(exc))
                    feedback += (
                        f"- attempt {attempt_index + 1} at thinking `{attempt_level}` "
                        f"failed deterministic checks: {reason}\n"
                    )
                    log.write(
                        f"[{now()}] attempt {attempt_index + 1} level={attempt_level} "
                        f"failed deterministic checks; skipping duplicate "
                        f"level={attempt_level} attempts: {reason}\n"
                    )
                    log.flush()
                    skip_level = attempt_level
                    if attempt_index == len(ladder) - 1:
                        raise
                except (GoalRPCError, GoalTimeoutError, RuntimeError) as exc:
                    last_error = exc
                    reason = sanitize_reason(str(exc))
                    feedback += (
                        f"- attempt {attempt_index + 1} at thinking `{attempt_level}` "
                        f"failed: {reason}\n"
                    )
                    log.write(
                        f"[{now()}] attempt {attempt_index + 1} level={attempt_level} "
                        f"failed, escalating: {reason}\n"
                    )
                    log.flush()
                    if attempt_index == len(ladder) - 1:
                        raise
            if last_error is not None:
                raise last_error

            if bool(task.get("push", True)) is False:
                raise RuntimeError("mandatory git push missing: task disabled push")
            with GIT_REMOTE_LOCK:
                solution = rebase_onto_remote(repo_dir, branch, cfg, askpass)
                ensure_working_tree_clean(repo_dir, cfg, askpass, cfg.psk_file)
                push_branch(repo_dir, branch, cfg, askpass, priority=priority)
                verify_remote_branch_contains(
                    repo_dir, branch, solution, cfg, askpass
                )
                ensure_working_tree_clean(repo_dir, cfg, askpass, cfg.psk_file)
                # Remove the queue entry only after the deterministic checks,
                # post-check, pre-prod validation and verified push have all
                # succeeded and the goal reached GOAL DONE. Failed/timed-out/
                # blocked/unverified tasks stay queued instead of disappearing.
                if blocked_result is None:
                    ensure_clean_repo(
                        queue_repo_name, queue_repo_dir, queue_branch, cfg, askpass
                    )
                    try:
                        consumed = consume_queue_entry(
                            task_id,
                            queue_repo_dir,
                            queue_branch,
                            cfg,
                            askpass,
                            required=from_queue,
                            queue_path=queue_path,
                        )
                    except RuntimeError as exc:
                        msg = str(exc)
                        if (
                            "mandatory git push failed" in msg
                            or "remote branch verification fetch failed" in msg
                        ):
                            raise InternalGitError(
                                f"queue consume failed: {msg}"
                            ) from exc
                        raise
                    if consumed is not None:
                        log.write(f"[{now()}] consumed task {task_id}\n")
                        log.flush()
                    elif not from_queue:
                        log.write(
                            f"[{now()}] trigger task {task_id} not in queue; "
                            "nothing to consume\n"
                        )
                        log.flush()
                elif from_queue:
                    log.write(
                        f"[{now()}] task blocked; keeping queue entry {task_id} "
                        "for operator retry\n"
                    )
                    log.flush()
            with STATE_LOCK:
                if blocked_result is not None:
                    state["tasks"][task_id].update(
                        {
                            "status": "blocked",
                            "finished_at": now(),
                            "exit_code": 0,
                            "commit": solution,
                            "spec_hash": spec_hash,
                            "goal_file": str(goal_path),
                            "blocked": True,
                            "error": "goal extension accepted GOAL BLOCKED; task retained in queue",
                        }
                    )
                    log.write(
                        f"[{now()}] task blocked commit={solution} spec={spec_hash} "
                        "queue_retained=true\n"
                    )
                else:
                    state["tasks"][task_id].update(
                        {
                            "status": "done",
                            "finished_at": now(),
                            "exit_code": 0,
                            "commit": solution,
                            "spec_hash": spec_hash,
                            "goal_file": str(goal_path),
                            "rpc_verified": True,
                        }
                    )
                    maybe_notify_p1_in_p0_merge(
                        task, state, solution, branch, repo_dir, cfg, askpass
                    )
                    log.write(
                        f"[{now()}] task done commit={solution} spec={spec_hash}\n"
                    )
        except PushPolicyError as exc:
            reason = sanitize_reason(str(exc))
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {
                        "status": "failed",
                        "finished_at": now(),
                        "error": f"push policy rejected: {reason}",
                    }
                )
            log.write(f"[{now()}] push policy rejected: {reason}\n")
        except GoalRejected as exc:
            reason = sanitize_reason(str(exc))
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {
                        "status": "failed",
                        "finished_at": now(),
                        "error": f"goal rejected: {reason}",
                    }
                )
            log.write(f"[{now()}] goal rejected: {reason}\n")
        except InternalGitError as exc:
            reason = sanitize_reason(str(exc)) or "queue endpoint unavailable"
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {
                        "status": "failed",
                        "finished_at": now(),
                        "error": reason[:1000],
                        "endpoint_error": True,
                    }
                )
                state["endpoint"] = {
                    "status": "blocked",
                    "reason": reason,
                    "at": now(),
                }
            log.write(f"[{now()}] task failed: {reason}\n")
        except Exception as exc:
            reason = sanitize_reason(str(exc))
            with STATE_LOCK:
                state["tasks"][task_id].update(
                    {
                        "status": "failed",
                        "finished_at": now(),
                        "error": reason[:1000],
                    }
                )
            try:
                tb = traceback.format_exc()
                cfg_local = locals().get("cfg")
                tb = sanitize_traceback(
                    tb, cfg_local if isinstance(cfg_local, GitConfig) else None
                )
                (job_dir / "worker-traceback.log").write_text(
                    tb + "\n", encoding="utf-8"
                )
            except OSError:
                pass
            log.write(f"[{now()}] task failed: {reason}\n")
        finally:
            if trigger_source is not None:
                cleanup_consumed_trigger(
                    goals_dir or GOALS_DIR,
                    trigger_source,
                    trigger_archive,
                )
            save_state(state)


def run_task(
    task: dict,
    state: dict,
    *,
    job_dir: Path | None = None,
    from_queue: bool = True,
    trigger_source: Path | None = None,
    trigger_archive: Path | None = None,
    goals_dir: Path | None = None,
) -> None:
    """Run one queue/trigger task; wildcard repo patterns expand to selected repos."""
    try:
        if is_wildcard_repo(task.get("repo")):
            run_wildcard_task(
                task,
                state,
                job_dir=job_dir,
                from_queue=from_queue,
                trigger_source=trigger_source,
                trigger_archive=trigger_archive,
                goals_dir=goals_dir,
            )
            return
    except GoalRejected as exc:
        task_id = str(task.get("id") or "invalid")
        state.setdefault("tasks", {})[task_id] = {
            "status": "failed",
            "finished_at": now(),
            "error": f"goal rejected: {sanitize_reason(str(exc))}",
            "queue_retained": bool(from_queue),
        }
        save_state(state)
        return
    run_task_in_repo(
        task,
        state,
        job_dir=job_dir,
        from_queue=from_queue,
        trigger_source=trigger_source,
        trigger_archive=trigger_archive,
        goals_dir=goals_dir,
    )

def selftest() -> int:
    import http.server
    import threading

    global STATE_DIR, PAUSE_FILE, STATE_FILE, CURRENT_PID_FILE, LOCK_FILE
    global REPO, QUEUE_PATH, BRANCH, TESTING_BRANCH, TESTING_QUEUE_PATH, TESTING_VM_NAME
    global GIT_URL_FILE, GIT_PSK_FILE, GIT_PREVIOUS_PSK_FILE
    global GH_TOKEN_FILE
    global ENDPOINT_TIMEOUT_SECONDS, GOALS_DIR, PI, TIMEOUT_SECONDS, THINKING_LADDER
    global GIT_COMMAND_TIMEOUT_SECONDS, GITHUB_API_URL

    saved = {
        "STATE_DIR": STATE_DIR,
        "PAUSE_FILE": PAUSE_FILE,
        "STATE_FILE": STATE_FILE,
        "CURRENT_PID_FILE": CURRENT_PID_FILE,
        "LOCK_FILE": LOCK_FILE,
        "REPO": REPO,
        "QUEUE_PATH": QUEUE_PATH,
        "BRANCH": BRANCH,
        "TESTING_BRANCH": TESTING_BRANCH,
        "TESTING_QUEUE_PATH": TESTING_QUEUE_PATH,
        "TESTING_VM_NAME": TESTING_VM_NAME,
        "GIT_URL_FILE": GIT_URL_FILE,
        "GIT_PSK_FILE": GIT_PSK_FILE,
        "GIT_PREVIOUS_PSK_FILE": GIT_PREVIOUS_PSK_FILE,
        "GH_TOKEN_FILE": GH_TOKEN_FILE,
        "ENDPOINT_TIMEOUT_SECONDS": ENDPOINT_TIMEOUT_SECONDS,
        "GIT_COMMAND_TIMEOUT_SECONDS": GIT_COMMAND_TIMEOUT_SECONDS,
        "GITHUB_API_URL": GITHUB_API_URL,
        "GOALS_DIR": GOALS_DIR,
        "PI": PI,
        "TIMEOUT_SECONDS": TIMEOUT_SECONDS,
        "THINKING_LADDER": THINKING_LADDER,
        "MODEL": MODEL,
    }
    saved_model = MODEL
    assert not str(PAUSE_FILE).startswith("/persist/"), (
        f"PAUSE_FILE must be runtime, not persistent: {PAUSE_FILE}"
    )
    git_env_keys = [
        "GIT_AUTHOR_NAME",
        "GIT_AUTHOR_EMAIL",
        "GIT_COMMITTER_NAME",
        "GIT_COMMITTER_EMAIL",
        "FAKE_PI_MODE",
        "FAKE_PI_RECORD",
        "FAKE_PI_PHASE_RECORD",
        "FAKE_PI_SEGMENTS",
        "FAKE_PI_POSTCHECK",
        "FAKE_PI_VALIDATE",
        "FAKE_PI_NEEDS_VALIDATION",
        "FAKE_PI_BROKEN_PY",
        "FAKE_PI_DETERMINISTIC",
        "FAKE_PI_DETERMINISTIC_STILL_BROKEN",
        "FAKE_NOTIFY_RECORD",
        "FAKE_NOTIFY_EXIT",
        "AGENT_QUEUE_NOTIFY_CMD",
        "AGENT_QUEUE_EVENT_LOG",
        "FAKE_PI_REPO_SELECT",
        "FAKE_PI_REPO_SELECT_FILE",
        "AGENT_QUEUE_MIRROR_ROOT",
    ]
    saved_git_env = {key: os.environ.get(key) for key in git_env_keys}
    # Model/thinking/hygiene policy: every queue phase runs deepseek-flash and
    # never selects deepseek-v4-pro/deepseek-pro; the default ladder starts at
    # off; worker environments keep Python bytecode out of the checkouts.
    assert MODEL == "deepseek-flash", f"unexpected queue model: {MODEL!r}"
    for banned in ("deepseek-v4-pro", "deepseek-pro"):
        assert banned not in MODEL, f"banned queue model: {MODEL!r}"
    assert THINKING_LADDER == ["off", "off", "off", "low", "low", "high", "max"], (
        f"unexpected default thinking ladder: {THINKING_LADDER!r}"
    )
    assert env().get("PYTHONPYCACHEPREFIX") == "/dev/shm", (
        f"worker env lost PYTHONPYCACHEPREFIX: {env().get('PYTHONPYCACHEPREFIX')!r}"
    )
    if "AGENT_QUEUE_SEGMENT_TIMEOUT_SECONDS" not in os.environ:
        assert SEGMENT_TIMEOUT_SECONDS >= TIMEOUT_SECONDS, (
            "default segment timeout caps the task timeout: "
            f"segment={SEGMENT_TIMEOUT_SECONDS:g}s task={TIMEOUT_SECONDS:g}s"
        )
    assert task_timeout_seconds({}) == TIMEOUT_SECONDS
    work = Path(tempfile.mkdtemp(prefix="agent-queue-selftest-"))
    # Phase recording proves every pi call (translate, segment, post-check,
    # validation, parse self-check, deterministic repair) used deepseek-flash.
    phase_record = work / "phases.jsonl"
    os.environ["FAKE_PI_PHASE_RECORD"] = str(phase_record)
    os.environ["FAKE_PI_REPO_SELECT"] = ""
    repo_select_file = work / "repo-select.json"
    os.environ["FAKE_PI_REPO_SELECT_FILE"] = str(repo_select_file)
    mirror_root = work / "mirrors"
    mirror_root.mkdir(parents=True, exist_ok=True)
    os.environ["AGENT_QUEUE_MIRROR_ROOT"] = str(mirror_root)
    server = None
    thread_errors: list[str] = []
    original_thread_hook = threading.excepthook

    def capture_thread_error(args: threading.ExceptHookArgs) -> None:
        thread_errors.append(sanitize_reason(str(args.exc_value)))

    threading.excepthook = capture_thread_error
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
        write_current_pid()
        assert CURRENT_PID_FILE.read_text(encoding="utf-8").strip() == str(os.getpid())
        CURRENT_PID_FILE.write_text("99999999\n", encoding="utf-8")
        clear_current_pid()
        assert CURRENT_PID_FILE.read_text(encoding="utf-8").strip() == "99999999"
        write_current_pid()
        clear_current_pid()
        assert not CURRENT_PID_FILE.exists()
        REPO = "owner/nixos"
        QUEUE_PATH = "agent-queue/queue.json"
        BRANCH = "main"
        TESTING_BRANCH = "testing"
        TESTING_QUEUE_PATH = "agent-queue/testing-queue.json"
        TESTING_VM_NAME = "s-testing-lowprio"
        ENDPOINT_TIMEOUT_SECONDS = 5.0
        THINKING_LADDER = ["off", "low", "max"]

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
        subprocess.run(["git", "-C", str(clone), "add", "-A"], env=bare_env, check=True)
        subprocess.run(
            ["git", "-C", str(clone), "commit", "-q", "-m", "agent-queue: selftest-task"],
            env=bare_env,
            check=True,
        )
        selftest_commit = rev_parse(clone, "HEAD", cfg, askpass, cfg.psk_file)
        push_branch(clone, "main", cfg, askpass, priority="P000")
        verify_remote_branch_contains(clone, "main", selftest_commit, cfg, askpass)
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
                    body = http_state.get("queue_body", queue_payload)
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

        # Malformed queue JSON must fail closed as a retried endpoint error,
        # not crash the long-running worker process.
        http_state["queue_body"] = b"{not valid json"
        http_state["accepted"] = {active_psk}
        state_bad_json: dict = {"tasks": {}}
        assert poll_queue(state_bad_json) is None
        assert state_bad_json["endpoint"]["status"] == "blocked"
        assert "not valid JSON" in state_bad_json["endpoint"]["reason"]
        assert not PAUSE_FILE.exists()
        http_state.pop("queue_body", None)

        # Unreachable configured internal endpoint is logged/retried and must
        # never self-pause the queue (only an explicit operator pause may).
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
        assert result is None, "unreachable endpoint should return None"
        assert not PAUSE_FILE.exists(), "endpoint error must not self-pause the queue"
        assert state["endpoint"]["status"] == "blocked"
        recorded = json.dumps(state)
        assert "127.0.0.1" not in recorded, "endpoint URL leaked into state"
        assert active_psk not in recorded and previous_psk not in recorded, (
            "PSK leaked into state"
        )

        # Unset/empty internal endpoint falls back to GitHub using gh-token, so
        # the worker keeps picking up pending P0 tasks without a forge.
        GIT_URL_FILE.write_text("\n", encoding="utf-8")
        GH_TOKEN_FILE = work / "gh-token"
        GH_TOKEN_FILE.write_text("selftest-gh-token\n", encoding="utf-8")
        fallback_cfg = load_git_config()
        assert fallback_cfg.github, "empty internal endpoint must select GitHub fallback"
        assert fallback_cfg.endpoint == "ssh://git@github.com/"
        assert fallback_cfg.psk == "selftest-gh-token"
        assert fallback_cfg.psk_file == GH_TOKEN_FILE
        assert fallback_cfg.psk != active_psk

        # Hung git/ssh commands must be killed as a process group and return a
        # bounded failure instead of holding GIT_REMOTE_LOCK or a worker slot.
        original_git_timeout = GIT_COMMAND_TIMEOUT_SECONDS
        GIT_COMMAND_TIMEOUT_SECONDS = 0.3
        started_git = time.monotonic()
        timed_out_git = run_git(
            ["-c", "alias.hang=!sleep 30", "hang"],
            cwd=work,
            cfg=cfg,
            askpass=askpass,
            psk_file=cfg.psk_file,
        )
        elapsed_git = time.monotonic() - started_git
        GIT_COMMAND_TIMEOUT_SECONDS = original_git_timeout
        assert timed_out_git.returncode == 124, timed_out_git
        assert elapsed_git < 5, f"hung git command took too long: {elapsed_git}"
        assert "timed out after" in timed_out_git.stderr, timed_out_git.stderr

        # ------------------------------------------------------------------
        # Hermetic goal/RPC/push/cleanup tests with a fake pi RPC process.
        # ------------------------------------------------------------------
        fake_pi = work / "fake-pi.py"
        fake_pi.write_text(
            """#!/usr/bin/env python3
import hashlib
import json
import os
import subprocess
import sys
import time
from pathlib import Path

record_path = os.environ.get("FAKE_PI_RECORD")
phase_record = os.environ.get("FAKE_PI_PHASE_RECORD")
mode = os.environ.get("FAKE_PI_MODE", "success")


def emit(obj):
    data = json.dumps(obj) + "\\n"
    if mode == "success-chunked":
        raw = data.encode("utf-8")
        step = max(1, len(raw) // 11)
        for index in range(0, len(raw), step):
            sys.stdout.buffer.write(raw[index:index + step])
            sys.stdout.buffer.flush()
            time.sleep(0.005)
        return
    sys.stdout.write(data)
    sys.stdout.flush()


def append_record(path, obj):
    if not path:
        return
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(obj) + "\\n")


if "--print" in sys.argv:
    phase = os.environ.get("AGENT_QUEUE_PHASE", "unknown")
    prompt_text = ""
    for arg in sys.argv:
        if arg.startswith("@") and Path(arg[1:]).is_file():
            prompt_text = Path(arg[1:]).read_text(encoding="utf-8")
    if phase == "repo-index":
        append_record(os.environ.get("FAKE_PI_PHASE_RECORD"), {"phase": phase, "argv": sys.argv, "prompt_has_index": "## Repo index" in prompt_text, "prompt_has_task": "## Task" in prompt_text, "cwd": os.getcwd(), "writes_repo": any(os.environ.get("AGENT_QUEUE_MIRROR_ROOT", "") and os.environ["AGENT_QUEUE_MIRROR_ROOT"] in a for a in sys.argv)})
        sel_file = os.environ.get("FAKE_PI_REPO_SELECT_FILE")
        if sel_file and Path(sel_file).is_file():
            try:
                sel_data = json.loads(Path(sel_file).read_text(encoding="utf-8"))
            except ValueError:
                sel_data = None
            print(json.dumps(sel_data if isinstance(sel_data, dict) else {"selected_repos": None}))
        else:
            print(json.dumps({"selected_repos": [r for r in os.environ.get("FAKE_PI_REPO_SELECT", "").split(",") if r], "reason": "selftest"}))
        sys.exit(0)
    append_record(phase_record, {
        "phase": phase,
        "argv": sys.argv,
        "cwd": os.getcwd(),
        "prompt_len": len(prompt_text),
        "prompt_has_goal": "## Parent goal" in prompt_text,
    })
    if phase == "translate":
        count = max(1, int(os.environ.get("FAKE_PI_SEGMENTS", "1")))
        segments = [
            {
                "id": f"s{i + 1}",
                "instruction": f"Implement segment {i + 1} of the parent task.",
                "acceptance": "Commit the segment change and show verification output.",
                "depends_on": [],
            }
            for i in range(count)
        ]
        out = {"summary": f"{count} segments", "segments": segments}
    elif phase == "postcheck":
        if os.environ.get("FAKE_PI_POSTCHECK") == "reject":
            out = {
                "ok": False,
                "issues": ["post-check selftest rejection"],
                "needs_validation": False,
                "validation_hint": "",
            }
        else:
            out = {
                "ok": True,
                "issues": [],
                "needs_validation": os.environ.get("FAKE_PI_NEEDS_VALIDATION") == "1",
                "validation_hint": "run the acceptance checks",
            }
    elif phase == "validate":
        if os.environ.get("FAKE_PI_VALIDATE") == "reject":
            out = {"ok": False, "evidence": "validation selftest rejection", "commands": []}
        elif os.environ.get("FAKE_PI_VALIDATE") == "empty":
            out = {"ok": True, "evidence": "", "commands": []}
        else:
            out = {"ok": True, "evidence": "selftest validation passed", "commands": ["true"]}
    elif phase == "selfcheck":
        Path("bad.py").write_text("VALUE = 1\\n", encoding="utf-8")
        subprocess.run(["git", "add", "-A"], check=True)
        subprocess.run(["git", "commit", "-q", "-m", "fix: repair python parse error"],
                       check=True)
        out = {"fixed": True, "files": ["bad.py"]}
    elif phase == "deterministic-repair":
        if os.environ.get("FAKE_PI_DETERMINISTIC") == "1":
            if os.environ.get("FAKE_PI_DETERMINISTIC_STILL_BROKEN") == "1":
                content = "{ broken = ; # again\\n"
            else:
                content = "{ }\\n"
            Path("changed.nix").write_text(content, encoding="utf-8")
            subprocess.run(["git", "add", "-A"], check=True)
            subprocess.run(["git", "commit", "-q", "-m",
                            "fix(deterministic-check): repair selftest file"],
                           check=True)
            out = {"fixed": True, "files": ["changed.nix"]}
        else:
            out = {"fixed": False, "files": []}
    else:
        out = {"ok": True}
    print(json.dumps(out))
    sys.exit(0)

line = sys.stdin.readline()
cmd = json.loads(line)
message = cmd.get("message", "")
if not message.startswith("/goal "):
    emit({"id": cmd.get("id"), "type": "response", "command": "prompt",
          "success": False, "error": "expected /goal @<goal-file> @<context-file>"})
    sys.exit(2)
tokens = message[len("/goal "):].split()
if not tokens or not all(t.startswith("@") and len(t) > 1 for t in tokens):
    emit({"id": cmd.get("id"), "type": "response", "command": "prompt",
          "success": False, "error": "expected @<file> tokens"})
    sys.exit(2)
goal_files = [Path(t[1:]) for t in tokens]
for path in goal_files:
    if not path.is_file():
        emit({"id": cmd.get("id"), "type": "response", "command": "prompt",
              "success": False, "error": f"goal file missing: {path}"})
        sys.exit(2)
goal_path = goal_files[0]
segment_id = os.environ.get("AGENT_QUEUE_SEGMENT_ID", "single")
append_record(record_path, {
    "argv": sys.argv,
    "cwd": os.getcwd(),
    "message": message,
    "segment_id": segment_id,
    "files": [str(path) for path in goal_files],
    "file_texts": {str(path): path.read_text(encoding="utf-8") for path in goal_files},
    "mode": mode,
})

if mode == "timeout":
    emit({"id": cmd.get("id"), "type": "response", "command": "prompt",
          "success": True, "data": {"disposition": "started"}})
    emit({"type": "agent_start"})
    subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    time.sleep(60)
    sys.exit(0)

if mode in ("success", "success-chunked", "blocked"):
    out_file = Path(f"solution-{segment_id}.txt" if mode != "blocked"
                    else f"blocker-{segment_id}.txt")
    out_file.write_text("work\\n", encoding="utf-8")
    if os.environ.get("FAKE_PI_BROKEN_PY") == "1":
        Path("bad.py").write_text("def broken(:\\n", encoding="utf-8")
    if os.environ.get("FAKE_PI_DETERMINISTIC") == "1":
        Path("changed.nix").write_text("{ broken = ;\\n", encoding="utf-8")
    subprocess.run(["git", "add", "-A"], check=True)
    subject = ("solution: implement goal" if mode != "blocked"
               else "BLOCKED: upstream is down")
    subprocess.run(["git", "commit", "-q", "-m", subject, "-m",
                    f"segment: {segment_id}\\ntried: probe\\noutput: refused\\ncannot: no route"],
                   check=True)
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    spec_hash = hashlib.sha256()
    for path in goal_files:
        spec_hash.update(path.read_text(encoding="utf-8").encode("utf-8"))
    spec = spec_hash.hexdigest()
    emit({"id": cmd.get("id"), "type": "response", "command": "prompt",
          "success": True, "data": {"disposition": "started"}})
    emit({"type": "agent_start"})
    if mode != "blocked":
        text = f"Implemented and verified.\\nspec: {spec}\\nsolution: {commit}\\nGOAL DONE"
        notice = ("Auto-continue stopped: GOAL DONE proof verified "
                  f"(spec hash + solution commit {commit} in {os.getcwd()}).")
    else:
        text = f"Blocked with a probe.\\nspec: {spec}\\nsolution: {commit}\\nGOAL BLOCKED"
        notice = ("Auto-continue stopped: GOAL BLOCKED accepted "
                  f"(blocker record {commit} in {os.getcwd()}).")
    emit({"type": "message_end", "message": {
        "role": "assistant",
        "content": [{"type": "text", "text": text}],
    }})
    emit({"type": "extension_ui_request", "id": "notify-1", "method": "notify",
          "message": notice, "notifyType": "info"})
    emit({"type": "agent_settled", "aborted": False})
    sys.stdin.read()
    sys.exit(0)
""",
            encoding="utf-8",
        )
        fake_pi.chmod(0o755)
        PI = str(fake_pi)
        fake_notify = work / "fake-notify.py"
        fake_notify.write_text(
            """#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

record = os.environ.get("FAKE_NOTIFY_RECORD")
if record:
    with open(record, "a", encoding="utf-8") as handle:
        handle.write(json.dumps({"argv": sys.argv[1:]}) + "\\n")
sys.exit(int(os.environ.get("FAKE_NOTIFY_EXIT", "0")))
""",
            encoding="utf-8",
        )
        fake_notify.chmod(0o755)
        notify_record = work / "notify.jsonl"
        os.environ["FAKE_NOTIFY_RECORD"] = str(notify_record)
        os.environ["FAKE_NOTIFY_EXIT"] = "0"
        os.environ["AGENT_QUEUE_NOTIFY_CMD"] = f"{sys.executable} {fake_notify}"
        os.environ["AGENT_QUEUE_EVENT_LOG"] = str(work / "band-events.jsonl")
        GOALS_DIR = work / "goals"
        GOALS_DIR.mkdir(parents=True, exist_ok=True)
        selftest_docs = {
            rel: f"# selftest mandatory doc {rel}\n"
            f"DOC-SENTINEL::{rel}::must-be-loaded\n"
            for rel in P0_MANDATORY_DOCS
        }

        goal_task_base = {
            "id": "goal-selftest-task",
            "repo": "nixos",
            "priority": "P000",
            "subagents": False,
            "task": "Implement the deterministic goal runner with verified push enforcement and tests.",
            "acceptance": "Show the diff, run py_compile and hermetic tests, then push to main.",
        }
        keep_task = {
            "id": "operator-owned-keep-task",
            "repo": "nixos",
            "priority": "P000",
            "subagents": False,
            "task": "Operator-owned task that must remain in the queue verbatim.",
            "acceptance": "Do not remove or rewrite this task entry when consuming another task.",
        }

        def write_bare_queue(bare_path: Path, tasks: list[dict]) -> None:
            seed_dir = bare_path.parent / "seed-inspect"
            if seed_dir.exists():
                shutil.rmtree(seed_dir)
            subprocess.run(
                ["git", "clone", "-q", str(bare_path), str(seed_dir)],
                env=bare_env,
                check=True,
            )
            qpath = seed_dir / "agent-queue" / "queue.json"
            qpath.parent.mkdir(parents=True, exist_ok=True)
            qpath.write_text(json.dumps({"tasks": tasks}, indent=2) + "\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(seed_dir), "add", "-A"], env=bare_env, check=True)
            subprocess.run(
                ["git", "-C", str(seed_dir), "commit", "-q", "-m", "seed queue"],
                env=bare_env,
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(seed_dir), "push", "-q", "origin", "main"],
                env=bare_env,
                check=True,
            )

        def read_bare_ref_text(bare_path: Path, ref: str, path: str) -> str:
            proc = subprocess.run(
                ["git", "--git-dir", str(bare_path), "show", f"{ref}:{path}"],
                env=bare_env,
                text=True,
                capture_output=True,
                check=True,
            )
            return proc.stdout

        def read_bare_text(bare_path: Path, path: str) -> str:
            return read_bare_ref_text(bare_path, "main", path)

        def bare_head(bare_path: Path) -> str:
            return subprocess.run(
                ["git", "--git-dir", str(bare_path), "rev-parse", "main"],
                env=bare_env,
                text=True,
                capture_output=True,
                check=True,
            ).stdout.strip()

        def bare_ref_contains(bare_path: Path, commit: str, ref: str = "main") -> bool:
            return (
                subprocess.run(
                    ["git", "--git-dir", str(bare_path), "merge-base", "--is-ancestor", commit, ref],
                    env=bare_env,
                    text=True,
                    capture_output=True,
                ).returncode
                == 0
            )

        def bare_subjects(bare_path: Path, ref: str = "main") -> list[str]:
            return subprocess.run(
                ["git", "--git-dir", str(bare_path), "log", "--format=%s", ref],
                env=bare_env,
                text=True,
                capture_output=True,
                check=True,
            ).stdout.splitlines()

        def bare_queue_ids(bare_path: Path) -> list[str]:
            return [
                t["id"]
                for t in json.loads(read_bare_text(bare_path, "agent-queue/queue.json"))["tasks"]
            ]

        def make_goal_repo(
            name: str,
            tasks: list[dict],
            docs: dict[str, str] | None = None,
            extra_files: dict[str, str] | None = None,
            repo_name: str = "nixos",
            tasks_ref: str = "main",
            base_branch: str = "main",
        ) -> tuple[Path, Path]:
            root = work / f"goal-remotes-{name}"
            bare_path = root / "owner" / f"{repo_name}.git"
            bare_path.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(
                ["git", "init", "--bare", "-q", "-b", base_branch, str(bare_path)],
                env=bare_env,
                check=True,
            )
            seed_dir = work / f"goal-seed-{name}"
            subprocess.run(
                ["git", "clone", "-q", str(bare_path), str(seed_dir)],
                env=bare_env,
                check=True,
                stderr=subprocess.DEVNULL,
            )
            qpath = seed_dir / "agent-queue" / "queue.json"
            qpath.parent.mkdir(parents=True, exist_ok=True)
            qpath.write_text(json.dumps({"tasks": tasks}, indent=2) + "\n", encoding="utf-8")
            (seed_dir / "README.md").write_text("seed\n", encoding="utf-8")
            for rel, text in (selftest_docs if docs is None else docs).items():
                doc_path = seed_dir / rel
                doc_path.parent.mkdir(parents=True, exist_ok=True)
                doc_path.write_text(text, encoding="utf-8")
            for rel, text in (extra_files or {}).items():
                extra_path = seed_dir / rel
                extra_path.parent.mkdir(parents=True, exist_ok=True)
                extra_path.write_text(text, encoding="utf-8")
            subprocess.run(["git", "-C", str(seed_dir), "add", "-A"], env=bare_env, check=True)
            subprocess.run(
                ["git", "-C", str(seed_dir), "commit", "-q", "-m", "seed"],
                env=bare_env,
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(seed_dir), "branch", "-M", base_branch],
                env=bare_env,
                check=True,
            )
            if tasks_ref != base_branch:
                subprocess.run(
                    ["git", "-C", str(seed_dir), "checkout", "-q", "-b", tasks_ref],
                    env=bare_env,
                    check=True,
                )
            subprocess.run(
                ["git", "-C", str(seed_dir), "push", "-q", "-u", "origin", tasks_ref],
                env=bare_env,
                check=True,
            )
            if tasks_ref != base_branch:
                subprocess.run(
                    ["git", "-C", str(seed_dir), "checkout", "-q", base_branch],
                    env=bare_env,
                    check=True,
                )
                subprocess.run(
                    ["git", "-C", str(seed_dir), "push", "-q", "origin", base_branch],
                    env=bare_env,
                    check=True,
                )
            subprocess.run(
                ["git", "-C", str(bare_path), "symbolic-ref", "HEAD", "refs/heads/main"],
                env=bare_env,
                check=True,
            )
            GIT_URL_FILE.write_text(root.as_uri() + "\n", encoding="utf-8")
            return bare_path, root

        def record_count(record_path: Path) -> int:
            if not record_path.is_file():
                return 0
            return len([line for line in record_path.read_text(encoding="utf-8").splitlines() if line.strip()])

        def seed_extra_repo(root: Path, repo_name: str) -> None:
            bare_path = root / "owner" / f"{repo_name}.git"
            bare_path.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run(
                ["git", "init", "--bare", "-q", "-b", "main", str(bare_path)],
                env=bare_env,
                check=True,
            )
            seed_dir = work / f"seed-extra-{root.name}-{repo_name}"
            subprocess.run(
                ["git", "clone", "-q", str(bare_path), str(seed_dir)],
                env=bare_env,
                check=True,
                stderr=subprocess.DEVNULL,
            )
            (seed_dir / "README.md").write_text("foreign seed\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(seed_dir), "add", "-A"], env=bare_env, check=True)
            subprocess.run(
                ["git", "-C", str(seed_dir), "commit", "-q", "-m", "foreign seed"],
                env=bare_env,
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(seed_dir), "branch", "-M", "main"],
                env=bare_env,
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(seed_dir), "push", "-q", "-u", "origin", "main"],
                env=bare_env,
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(bare_path), "symbolic-ref", "HEAD", "refs/heads/main"],
                env=bare_env,
                check=True,
            )

        def run_case(
            name: str,
            mode: str,
            *,
            task_patch: dict | None = None,
            setup=None,
            from_queue: bool = True,
            trigger_source: Path | None = None,
            trigger_archive: Path | None = None,
            extra_tasks: list[dict] | None = None,
            docs: dict[str, str] | None = None,
            extra_repo: str | None = None,
            extra_files: dict[str, str] | None = None,
            keep_entry: bool = True,
            repo_name: str = "nixos",
            tasks_ref: str = "main",
        ):
            task = dict(goal_task_base)
            task["id"] = f"goal-{name}"
            if task_patch:
                task.update(task_patch)
            tasks = [task, keep_task] if keep_entry else [task]
            if extra_tasks is not None:
                tasks = [task, *extra_tasks]
            bare_path, _root = make_goal_repo(
                name,
                tasks,
                docs=docs,
                extra_files=extra_files,
                repo_name=repo_name,
                tasks_ref=tasks_ref,
            )
            if extra_repo:
                seed_extra_repo(_root, extra_repo)
            if setup is not None:
                setup(bare_path)
            os.environ["FAKE_PI_MODE"] = mode
            record = work / f"record-{name}.jsonl"
            os.environ["FAKE_PI_RECORD"] = str(record)
            state: dict = {"tasks": {}}
            job_dir = work / f"job-{name}"
            run_task(
                task,
                state,
                job_dir=job_dir,
                from_queue=from_queue,
                trigger_source=trigger_source,
                trigger_archive=trigger_archive,
                goals_dir=GOALS_DIR,
            )
            return bare_path, task, state, record, job_dir

        # Priority parsing, canonical band classification and push-policy boundaries.
        assert parse_task_priority({"priority": "P000"}) == ("P000", 0)
        assert parse_task_priority({"priority": "P001"}) == ("P001", 1)
        assert parse_task_priority({"priority": "P099"}) == ("P099", 99)
        assert parse_task_priority({"priority": "p099"}) == ("P099", 99)
        assert parse_task_priority({"priority": "P100"}) == ("P100", 100)
        assert parse_task_priority({"priority": "P199"}) == ("P199", 199)
        assert parse_task_priority({"priority": "P200"}) == ("P200", 200)
        assert parse_task_priority({"priority": "P299"}) == ("P299", 299)
        assert parse_task_priority({"priority": "P999"}) == ("P999", 999)
        assert priority_band(0) == "P000-P099"
        assert priority_band(99) == "P000-P099"
        assert priority_band(100) == "P100-P199"
        assert priority_band(199) == "P100-P199"
        assert priority_band(200) == "P200-P999"
        assert priority_band(999) == "P200-P999"
        assert validate_task_push_policy(
            {"priority": "P000", "branch": "main"}
        ) == ("P000", "main")
        assert validate_task_push_policy(
            {"priority": "P099", "branch": "main"}
        ) == ("P099", "main")
        assert validate_task_push_policy(
            {"priority": "P100", "id": "p1-task"}
        ) == ("P100", "preprod/p1-task")
        assert validate_task_push_policy(
            {"priority": "P199", "id": "p199-task"}
        ) == ("P199", "preprod/p199-task")
        assert validate_task_push_policy(
            {"priority": "P100", "branch": "agent/p1-task"}
        ) == ("P100", "agent/p1-task")
        assert validate_task_push_policy({"priority": "P200"}) == ("P200", "testing")
        assert validate_task_push_policy(
            {"priority": "P200", "branch": "testing"}
        ) == ("P200", "testing")
        assert validate_task_push_policy({"priority": "P999"}) == ("P999", "testing")
        # P200-P999 never routes to an arbitrary branch.
        try:
            validate_task_push_policy({"priority": "P299", "branch": "agent/p2-task"})
            raise AssertionError("P200-P999 arbitrary branch allowed")
        except PushPolicyError:
            pass
        # P100-P199 never routes to testing or main.
        try:
            validate_task_push_policy({"priority": "P100", "branch": "testing"})
            raise AssertionError("P100-P199 testing branch allowed")
        except PushPolicyError:
            pass
        for priority in ("P100", "P199", "P200", "P299", "P999"):
            try:
                validate_task_push_policy({"priority": priority, "branch": "main"})
                raise AssertionError(f"non-P000-P099 priority {priority} direct main allowed")
            except PushPolicyError:
                pass
        for bad_task in (
            {},
            {"priority": ""},
            {"priority": "high"},
            {"priority": "P0"},
            {"priority": "P1"},
            {"priority": "P2"},
            {"priority": "P3"},
            {"priority": "P99"},
            {"priority": "P1000"},
        ):
            try:
                validate_task_push_policy(dict(bad_task, branch="main"))
                raise AssertionError(f"malformed priority allowed: {bad_task}")
            except PushPolicyError:
                pass
        ordered = order_queue_tasks(
            [
                {"id": "p1-a", "priority": "P100"},
                {"id": "p0-b", "priority": "P000"},
                {"id": "p2-c", "priority": "P200"},
                {"id": "p0-d", "priority": "P000"},
                {"id": "p1-e", "priority": "P199"},
                {"id": "p2-f", "priority": "P999"},
            ]
        )
        assert [t["id"] for t in ordered] == [
            "p0-b", "p0-d", "p1-a", "p1-e", "p2-c", "p2-f"
        ], f"band ordering/FIFO wrong: {ordered}"

        # Strict numeric PXXX ordering regardless of queue-file order, ties
        # broken deterministically by original index (stable FIFO).
        mixed = [
            {"id": "n999", "priority": "P999"},
            {"id": "n100", "priority": "P100"},
            {"id": "n004", "priority": "P004"},
            {"id": "n200", "priority": "P200"},
            {"id": "n001", "priority": "P001"},
            {"id": "n199", "priority": "P199"},
            {"id": "n009", "priority": "P009"},
            {"id": "n000", "priority": "P000"},
        ]
        assert [t["priority"] for t in order_queue_tasks(mixed)] == [
            "P000", "P001", "P004", "P009", "P100", "P199", "P200", "P999"
        ], "numeric PXXX ordering wrong"
        for permutation in (
            list(reversed(mixed)),
            mixed[3:] + mixed[:3],
            [mixed[i] for i in (1, 5, 0, 7, 2, 6, 4, 3)],
        ):
            assert [t["priority"] for t in order_queue_tasks(permutation)] == [
                "P000", "P001", "P004", "P009", "P100", "P199", "P200", "P999"
            ], "numeric ordering must not depend on queue-file order"

        # Boundary ordering across the band edges: P099<P100<P199<P200.
        boundary = [
            {"id": "200", "priority": "P200"},
            {"id": "100", "priority": "P100"},
            {"id": "199", "priority": "P199"},
            {"id": "099", "priority": "P099"},
        ]
        assert [t["priority"] for t in order_queue_tasks(boundary)] == [
            "P099", "P100", "P199", "P200"
        ], "band boundary order P099<P100<P199<P200 wrong"

        # Missing/malformed priorities sort last (fail-closed) and are kept,
        # in original relative order; valid priorities still come first.
        invalid = [
            {"id": "bad-empty", "priority": ""},
            {"id": "valid-004", "priority": "P004"},
            {"id": "bad-short", "priority": "P9"},
            {"id": "valid-000", "priority": "P000"},
            {"id": "missing"},
            {"id": "valid-100", "priority": "P100"},
            {"id": "bad-word", "priority": "high"},
        ]
        got = order_queue_tasks(invalid)
        assert len(got) == len(invalid), "order_queue_tasks dropped a task"
        assert [t["id"] for t in got[:3]] == [
            "valid-000", "valid-004", "valid-100"
        ], f"valid priorities not first: {got}"
        assert [t["id"] for t in got[3:]] == [
            "bad-empty", "bad-short", "missing", "bad-word"
        ], f"invalid priorities not preserved last in FIFO order: {got}"

        # Deterministic tie-break: equal priorities preserve original order
        # (stable FIFO), including across repeated sort calls.
        tie = [
            {"id": "tie-a", "priority": "P100"},
            {"id": "tie-b", "priority": "P100"},
            {"id": "tie-c", "priority": "P100"},
        ]
        assert [t["id"] for t in order_queue_tasks(tie)] == [
            "tie-a", "tie-b", "tie-c"
        ], "equal-priority tie-break not stable FIFO"
        assert order_queue_tasks(list(tie)) == order_queue_tasks(list(tie))
        assert order_queue_tasks(list(reversed(tie))) == list(reversed(tie))

        retry_task = {
            "id": "retry-policy-task",
            "repo": "nixos",
            "priority": "P001",
            "subagents": False,
            "task": "Retry a failed queued task after cooldown.",
            "acceptance": "Show the check output after retry.",
        }
        assert task_retry_allowed(retry_task, None) is True
        assert task_retry_allowed(
            retry_task,
            {"status": "failed", "error": "push policy rejected: non-P0 priority P1"},
        ) is True
        assert task_retry_allowed(
            dict(retry_task, priority="P100", branch="main"),
            {"status": "failed", "error": "push policy rejected: stale"},
        ) is False
        assert task_retry_allowed(retry_task, {"status": "done"}) is False
        assert task_retry_allowed(retry_task, {"status": "running"}) is False
        for invalid_retry in (
            {k: v for k, v in retry_task.items() if k != "subagents"},
            dict(retry_task, acceptance="ok"),
            dict(retry_task, timeout_seconds=0),
            dict(retry_task, timeout_seconds="nan"),
            dict(retry_task, timeout_seconds="inf"),
            dict(retry_task, timeout_seconds=True),
            dict(retry_task, branch=""),
            dict(retry_task, push="no"),
            dict(retry_task, notify=[""]),
            dict(retry_task, verify_hosts=""),
            dict(retry_task, linked_issue=7),
        ):
            assert task_retry_allowed(
                invalid_retry, {"status": "failed", "error": "goal rejected"}
            ) is False, f"permanently invalid task was retried: {invalid_retry}"
            assert task_retry_allowed(invalid_retry, None) is False, (
                f"brand-new invalid queue task was launched: {invalid_retry}"
            )
        assert task_retry_allowed(
            dict(retry_task, timeout_seconds=30, push=False), None
        ) is True
        try:
            task_timeout_seconds({"timeout_seconds": "inf"})
            raise AssertionError("infinite task timeout accepted")
        except GoalRejected:
            pass
        try:
            task_timeout_seconds({"timeout_seconds": "nan"})
            raise AssertionError("NaN task timeout accepted")
        except GoalRejected:
            pass
        failed_trigger_task = {
            "id": "trigger-retry",
            "repo": "nixos",
            "priority": "P000",
            "subagents": False,
            "task": "Retry failed trigger.",
            "acceptance": "Run once.",
        }
        assert trigger_task_should_launch(
            failed_trigger_task, None, False
        ) is True
        assert trigger_task_should_launch(
            failed_trigger_task, {"status": "failed"}, False
        ) is True
        assert trigger_task_should_launch(
            failed_trigger_task, {"status": "blocked"}, False
        ) is True
        assert trigger_task_should_launch(
            failed_trigger_task, {"status": "blocked"}, True
        ) is False
        assert trigger_task_should_launch(
            failed_trigger_task, {"status": "done"}, False
        ) is False
        assert trigger_task_should_launch(
            failed_trigger_task, None, True
        ) is False
        recent_failure = datetime.now(timezone.utc).isoformat(timespec="seconds")
        assert task_retry_allowed(
            retry_task,
            {"status": "failed", "finished_at": recent_failure},
        ) is False
        old_failure = datetime.fromtimestamp(
            datetime.now(timezone.utc).timestamp() - FAILED_RETRY_SECONDS - 10,
            timezone.utc,
        ).isoformat(timespec="seconds")
        assert task_retry_allowed(
            retry_task,
            {"status": "failed", "finished_at": old_failure},
        ) is True

        parsed_segments = parse_segments(
            '{"segments":[{"id":"b","instruction":"second",'
            '"acceptance":"check b","depends_on":["a"]},'
            '{"id":"a","instruction":"first","acceptance":"check a"}]}'
        )
        assert [seg["id"] for seg in parsed_segments] == ["b", "a"]
        assert segment_waves(parsed_segments) == [[parsed_segments[1]], [parsed_segments[0]]]
        try:
            segment_waves([
                {"id": "x", "instruction": "x", "acceptance": "x", "depends_on": ["y"]},
                {"id": "y", "instruction": "y", "acceptance": "y", "depends_on": ["x"]},
            ])
            raise AssertionError("segment dependency cycle allowed")
        except GoalRPCError:
            pass
        assert extract_json_object('prose\n```json\n{"ok": true}\n```') == {"ok": True}
        assert parse_thinking_ladder("none, none, low, max") == ["off", "off", "low", "max"]
        assert clamp_thinking_level("max", "off") == "off"
        assert clamp_thinking_level("low", "high") == "low"
        assert clamp_thinking_level("none", "low") == "off"
        sample_error = (
            "error: Cannot build '/nix/store/x-unit-script-autopersist-sync-start.drv' "
            "for nixos-system-s-k3s-tau-26.11 and nixos-system-s-k3s-sigma-26.11"
        )
        sample_task = {
            "task": sample_error,
            "acceptance": "verify",
            "verify_units": ["autopersist-sync"],
        }
        sample_hosts = candidate_check_hosts(
            sample_task,
            ["nixos/virtual-machine/nixos-shell-vm/s-k3s-tau/autopersist.nix"],
        )
        assert "s-k3s-tau" in sample_hosts and "s-k3s-sigma" in sample_hosts, sample_hosts
        assert "autopersist-sync" in candidate_check_units(sample_task, [], work)

        # Success: goal file, RPC dispatch, verified proof, push, queue removal,
        # and at-most-once second invocation. P0 direct-main is the exception.
        bare_ok, task_ok, state_ok, record_ok, job_ok = run_case("success", "success")
        entry_ok = state_ok["tasks"][task_ok["id"]]
        assert entry_ok["status"] == "done", f"success task failed: {entry_ok}"
        assert entry_ok["rpc_verified"] is True
        goal_file_ok = Path(entry_ok["goal_file"])
        assert goal_file_ok.is_file(), "goal file was not written outside the repo"
        assert job_ok in goal_file_ok.parents, "goal file must live in the job directory"
        goal_text_ok = goal_file_ok.read_text(encoding="utf-8")
        assert task_ok["task"] in goal_text_ok and task_ok["acceptance"] in goal_text_ok
        context_file_ok = Path(entry_ok["context_file"])
        assert context_file_ok == job_ok / "p0-context.md"
        assert context_file_ok.is_file(), "mandatory P0 context file was not written"
        assert job_ok in context_file_ok.parents
        context_text_ok = context_file_ok.read_text(encoding="utf-8")
        assert [d["path"] for d in entry_ok["context_docs"]] == list(
            P0_MANDATORY_DOCS
        )
        for rel, text in selftest_docs.items():
            assert text in context_text_ok, f"context missing exact doc content: {rel}"
            assert f"DOC-SENTINEL::{rel}::must-be-loaded" in context_text_ok
        expected_spec = hashlib.sha256(
            (goal_text_ok + context_text_ok).encode("utf-8")
        ).hexdigest()
        assert entry_ok["spec_hash"] == expected_spec
        records_ok = [
            json.loads(line)
            for line in record_ok.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert len(records_ok) == 1, "fake pi should be launched once per segment"
        assert "--mode" in records_ok[0]["argv"] and "rpc" in records_ok[0]["argv"]
        segment_goal_ok = job_ok / "segments" / "s1" / "goal.md"
        assert segment_goal_ok.is_file(), "segment goal file was not written"
        assert records_ok[0]["message"] == (
            f"/goal @{segment_goal_ok} @{context_file_ok}"
        )
        assert records_ok[0]["files"] == [
            str(segment_goal_ok),
            str(context_file_ok),
        ]
        assert records_ok[0]["file_texts"][str(context_file_ok)] == context_text_ok
        assert records_ok[0]["argv"][records_ok[0]["argv"].index("--thinking") + 1] == "off"
        solution_ok = entry_ok["commit"]
        assert bare_ref_contains(bare_ok, solution_ok), "verified remote should contain solution commit"
        remote_queue_ok = json.loads(
            read_bare_text(bare_ok, "agent-queue/queue.json")
        )
        assert [t["id"] for t in remote_queue_ok["tasks"]] == [keep_task["id"]]
        assert remote_queue_ok["tasks"][0] == keep_task
        assert "testing push street" in goal_text_ok, "P000-P199 goal missing testing-branch precheck"
        assert "concrete, reproducible tests against the affected" in goal_text_ok
        assert TESTING_VM_NAME in goal_text_ok, "P000-P199 goal missing testing VM precheck"
        assert "endpoint" not in goal_text_ok and "psk" not in goal_text_ok
        assert "endpoint" not in context_text_ok and "psk" not in context_text_ok
        status_ok_local = subprocess.run(
            ["git", "-C", str(job_ok / "repo"), "status", "--porcelain"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout
        assert status_ok_local == "", "working tree should be clean after success"
        assert entry_ok.get("segments") == ["s1"]
        assert (job_ok / "segments.json").is_file()
        assert (job_ok / "checks.json").is_file()
        assert entry_ok.get("checks", {}).get("ok") is True
        assert (job_ok / "postcheck.json").is_file()
        assert (job_ok / "validation.json").is_file()
        assert "## Deterministic checks" in (job_ok / "postcheck-prompt.md").read_text(encoding="utf-8")
        assert "## Deterministic checks" in (job_ok / "validate-prompt.md").read_text(encoding="utf-8")
        worker_log_ok = (job_ok / "worker.log").read_text(encoding="utf-8")
        assert "attempt 1/3 level=off translate/segment" in worker_log_ok
        assert "post-check with model=" in worker_log_ok and "thinking=off" in worker_log_ok
        assert "pre-prod validation with model=" in worker_log_ok and "thinking=off" in worker_log_ok
        assert (
            worker_log_ok.index("post-check with model=")
            < worker_log_ok.index(f"consumed task {task_ok['id']}")
        ), "queue entry was consumed before the post-check ran"
        assert (
            worker_log_ok.index("pre-prod validation with model=")
            < worker_log_ok.index(f"consumed task {task_ok['id']}")
        ), "queue entry was consumed before validation ran"
        assert (job_ok / "segments.json").is_file()
        assert record_ok.read_text(encoding="utf-8").count("\n") == 1
        record_ok_obj = json.loads(record_ok.read_text(encoding="utf-8").splitlines()[0])
        assert record_ok_obj["argv"][record_ok_obj["argv"].index("--thinking") + 1] == "off"

        # Same queue task again must not launch pi a second time.
        state_again: dict = {"tasks": {}}
        run_task(
            task_ok,
            state_again,
            job_dir=work / "job-success-second",
            from_queue=True,
        )
        assert record_count(record_ok) == 1, "consumed queue task relaunched pi"
        assert state_again["tasks"][task_ok["id"]]["status"] == "failed"

        # P000-P099 may push directly to main (P099 boundary included).
        bare_p000, task_p000, state_p000, record_p000, _job_p000 = run_case(
            "p000-direct-main", "success", task_patch={"priority": "P000"}
        )
        entry_p000 = state_p000["tasks"][task_p000["id"]]
        assert entry_p000["status"] == "done", f"P000 direct main failed: {entry_p000}"
        assert bare_ref_contains(bare_p000, entry_p000["commit"])
        assert record_count(record_p000) == 1

        bare_p099, task_p099, state_p099, record_p099, _job_p099 = run_case(
            "p099-direct-main", "success", task_patch={"priority": "P099"}
        )
        entry_p099 = state_p099["tasks"][task_p099["id"]]
        assert entry_p099["status"] == "done", f"P099 direct main failed: {entry_p099}"
        assert bare_ref_contains(bare_p099, entry_p099["commit"])
        assert record_count(record_p099) == 1

        # P100-P199 defaults to a preprod/task branch, never main.
        bare_p1, task_p1, state_p1, record_p1, job_p1 = run_case(
            "p100-preprod-default", "success", task_patch={"priority": "P100"}
        )
        entry_p1 = state_p1["tasks"][task_p1["id"]]
        assert entry_p1["status"] == "done", f"P100 preprod route failed: {entry_p1}"
        default_p1_branch = f"preprod/{task_p1['id']}"
        assert entry_p1["branch"] == default_p1_branch
        assert record_count(record_p1) == 1
        branch_head_p1 = subprocess.run(
            ["git", "--git-dir", str(bare_p1), "rev-parse", default_p1_branch],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()
        assert branch_head_p1 == entry_p1["commit"]
        main_subjects_p1 = subprocess.run(
            ["git", "--git-dir", str(bare_p1), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert main_subjects_p1 == [
            f"chore(agent-queue): consume {task_p1['id']}",
            "seed",
        ], f"P100 default route must only consume its main queue entry: {main_subjects_p1}"
        assert [t["id"] for t in json.loads(read_bare_text(bare_p1, "agent-queue/queue.json"))["tasks"]] == [
            keep_task["id"]
        ], "P100 default route did not consume the main queue entry"
        assert [t["id"] for t in json.loads(read_bare_ref_text(bare_p1, default_p1_branch, "agent-queue/queue.json"))["tasks"]] == [
            task_p1["id"],
            keep_task["id"],
        ]

        # P100-P199 explicit main target is rejected fail-closed before pi/push.
        bare_p1m, task_p1m, state_p1m, record_p1m, job_p1m = run_case(
            "p1-direct-main",
            "success",
            task_patch={"priority": "P100", "branch": "main"},
        )
        entry_p1m = state_p1m["tasks"][task_p1m["id"]]
        assert entry_p1m["status"] == "failed", f"P100 direct main was not rejected: {entry_p1m}"
        assert "push policy rejected" in entry_p1m.get("error", "")
        assert "non-P000-P099 priority P100 may not push directly to main" in entry_p1m.get("error", "")
        assert record_count(record_p1m) == 0, "P100 direct-main launched pi"
        assert not (job_p1m / "goal.md").exists()
        remote_queue_p1m = json.loads(read_bare_text(bare_p1m, "agent-queue/queue.json"))
        assert [t["id"] for t in remote_queue_p1m["tasks"]] == [
            task_p1m["id"],
            keep_task["id"],
        ], "P100 direct-main modified main queue"
        main_subjects_p1m = subprocess.run(
            ["git", "--git-dir", str(bare_p1m), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert main_subjects_p1m == ["seed"], "P100 direct-main pushed to main"

        # P199 (upper P100-P199 boundary) also defaults to preprod/task branch.
        bare_p199, task_p199, state_p199, record_p199, _job_p199 = run_case(
            "p199-preprod-default", "success", task_patch={"priority": "P199"}
        )
        entry_p199 = state_p199["tasks"][task_p199["id"]]
        assert entry_p199["status"] == "done", f"P199 preprod route failed: {entry_p199}"
        assert entry_p199["branch"] == f"preprod/{task_p199['id']}"
        assert record_count(record_p199) == 1
        p1_route_events = [
            r for r in (
                [json.loads(line) for line in Path(os.environ["AGENT_QUEUE_EVENT_LOG"]).read_text(encoding="utf-8").splitlines() if line.strip()]
                if Path(os.environ["AGENT_QUEUE_EVENT_LOG"]).is_file()
                else []
            )
            if r.get("event") == "p1_created_notify_p0" and r.get("task_id") == task_p1["id"]
        ]
        assert len(p1_route_events) == 1, f"P100 route did not emit creation event: {p1_route_events}"

        # P200-P999 direct-main is also rejected fail-closed before pi launch/push.
        bare_p2m, task_p2m, state_p2m, record_p2m, job_p2m = run_case(
            "p2-direct-main",
            "success",
            task_patch={"priority": "P200", "branch": "main"},
        )
        entry_p2m = state_p2m["tasks"][task_p2m["id"]]
        assert entry_p2m["status"] == "failed", f"P2 direct main was not rejected: {entry_p2m}"
        assert "push policy rejected" in entry_p2m.get("error", "")
        assert record_count(record_p2m) == 0, "P2 direct-main launched pi"
        assert not (job_p2m / "goal.md").exists()
        main_bare_p2m = subprocess.run(
            ["git", "--git-dir", str(bare_p2m), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert main_bare_p2m == ["seed"], "P2 direct-main pushed to main"

        # Non-P0 with a separate task branch is routed there; main is untouched.
        def add_task_branch(branch: str):
            def setup_branch(bare_path: Path) -> None:
                subprocess.run(
                    ["git", "--git-dir", str(bare_path), "branch", branch, "main"],
                    env=bare_env,
                    check=True,
                )
            return setup_branch

        routed_branch = "agent/p1-routed-task"
        bare_p1r, task_p1r, state_p1r, record_p1r, job_p1r = run_case(
            "nonp0-task-branch",
            "success",
            task_patch={"priority": "P100", "branch": routed_branch},
            setup=add_task_branch(routed_branch),
        )
        entry_p1r = state_p1r["tasks"][task_p1r["id"]]
        assert entry_p1r["status"] == "done", f"non-P000-P099 task branch failed: {entry_p1r}"
        assert record_count(record_p1r) == 1
        branch_head_p1r = subprocess.run(
            ["git", "--git-dir", str(bare_p1r), "rev-parse", routed_branch],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()
        assert branch_head_p1r == entry_p1r["commit"]
        main_subjects_p1r = subprocess.run(
            ["git", "--git-dir", str(bare_p1r), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert main_subjects_p1r == [
            f"chore(agent-queue): consume {task_p1r['id']}",
            "seed",
        ], f"routed non-P000-P099 task pushed code to main: {main_subjects_p1r}"
        remote_main_queue_p1r = json.loads(
            read_bare_text(bare_p1r, "agent-queue/queue.json")
        )
        assert [t["id"] for t in remote_main_queue_p1r["tasks"]] == [
            keep_task["id"]
        ]
        remote_task_queue_p1r = json.loads(
            read_bare_ref_text(bare_p1r, routed_branch, "agent-queue/queue.json")
        )
        assert [t["id"] for t in remote_task_queue_p1r["tasks"]] == [
            task_p1r["id"],
            keep_task["id"],
        ]
        goal_text_p1r = (job_p1r / "goal.md").read_text(encoding="utf-8")
        assert "must not push directly to `main`" in goal_text_p1r
        assert routed_branch in goal_text_p1r

        # P200-P999 with no branch routes to the testing branch's testing queue;
        # main is untouched and the queue entry is consumed on testing.
        def add_testing_queue_branch(
            task_id: str, task_patch: dict, *, omit_docs: bool = False
        ):
            def setup_testing(bare_path: Path) -> None:
                seed_testing = work / f"seed-testing-{task_id}"
                if seed_testing.exists():
                    shutil.rmtree(seed_testing)
                subprocess.run(
                    ["git", "clone", "-q", str(bare_path), str(seed_testing)],
                    env=bare_env,
                    check=True,
                    stderr=subprocess.DEVNULL,
                )
                subprocess.run(
                    ["git", "-C", str(seed_testing), "checkout", "-q", "-b", TESTING_BRANCH],
                    env=bare_env,
                    check=True,
                )
                if omit_docs:
                    for rel in P0_MANDATORY_DOCS:
                        doc = seed_testing / rel
                        if doc.exists():
                            doc.unlink()
                qpath_testing = seed_testing / TESTING_QUEUE_PATH
                qpath_testing.parent.mkdir(parents=True, exist_ok=True)
                queued = dict(goal_task_base)
                queued.update(task_patch)
                queued["id"] = task_id
                qpath_testing.write_text(
                    json.dumps({"tasks": [queued, keep_task]}, indent=2) + "\n",
                    encoding="utf-8",
                )
                subprocess.run(
                    ["git", "-C", str(seed_testing), "add", "-A"],
                    env=bare_env,
                    check=True,
                )
                subprocess.run(
                    ["git", "-C", str(seed_testing), "commit", "-q", "-m", "seed testing queue"],
                    env=bare_env,
                    check=True,
                )
                subprocess.run(
                    ["git", "-C", str(seed_testing), "push", "-q", "origin", TESTING_BRANCH],
                    env=bare_env,
                    check=True,
                )
            return setup_testing

        bare_p2r, task_p2r, state_p2r, record_p2r, job_p2r = run_case(
            "p2-testing-branch",
            "success",
            task_patch={"priority": "P200"},
            setup=add_testing_queue_branch(
                "goal-p2-testing-branch", {"priority": "P200"}, omit_docs=True
            ),
        )
        entry_p2r = state_p2r["tasks"][task_p2r["id"]]
        assert entry_p2r["status"] == "done", f"P2 testing branch failed: {entry_p2r}"
        assert record_count(record_p2r) == 1
        testing_head_p2r = subprocess.run(
            ["git", "--git-dir", str(bare_p2r), "rev-parse", TESTING_BRANCH],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()
        assert bare_ref_contains(bare_p2r, entry_p2r["commit"], TESTING_BRANCH)
        main_subjects_p2r = subprocess.run(
            ["git", "--git-dir", str(bare_p2r), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert main_subjects_p2r == ["seed"], "P2 testing task pushed to main"
        remote_main_queue_p2r = json.loads(
            read_bare_text(bare_p2r, "agent-queue/queue.json")
        )
        assert [t["id"] for t in remote_main_queue_p2r["tasks"]] == [
            task_p2r["id"],
            keep_task["id"],
        ], "P2 testing task modified main queue"
        remote_testing_queue_p2r = json.loads(
            read_bare_ref_text(bare_p2r, TESTING_BRANCH, TESTING_QUEUE_PATH)
        )
        assert [t["id"] for t in remote_testing_queue_p2r["tasks"]] == [
            keep_task["id"]
        ]
        goal_text_p2r = (job_p2r / "goal.md").read_text(encoding="utf-8")
        assert TESTING_BRANCH in goal_text_p2r
        assert TESTING_VM_NAME in goal_text_p2r
        assert "must not push directly to `main`" in goal_text_p2r
        context_text_p2r = (job_p2r / "p0-context.md").read_text(encoding="utf-8")
        for rel, text in selftest_docs.items():
            assert text in context_text_p2r, (
                f"testing branch missing {rel} did not fall back to main doc"
            )
        log_text_p2r = (job_p2r / "worker.log").read_text(encoding="utf-8")
        assert "mandatory doc fallback loaded" in log_text_p2r
        p2_route_events = [
            r for r in (
                [json.loads(line) for line in Path(os.environ["AGENT_QUEUE_EVENT_LOG"]).read_text(encoding="utf-8").splitlines() if line.strip()]
                if Path(os.environ["AGENT_QUEUE_EVENT_LOG"]).is_file()
                else []
            )
            if r.get("event") == "p2_feature_request_notify_p1" and r.get("task_id") == task_p2r["id"]
        ]
        assert len(p2_route_events) == 1, f"P200 route did not emit testing-request event: {p2_route_events}"

        # Cross-band metadata notifications: dedup, updates, sanitization and
        # failure isolation through the external event log/mail foundation.
        event_log = Path(os.environ["AGENT_QUEUE_EVENT_LOG"])

        def event_records() -> list[dict]:
            if not event_log.is_file():
                return []
            return [
                json.loads(line)
                for line in event_log.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]

        state_ev = {"tasks": {}, "notifications": {}, "seen_tasks": {}}
        task_p1_ev = {
            "id": "ev-p1-notify",
            "repo": "nixos",
            "priority": "P100",
            "requester": "operator-role",
            "origin": "mail",
            "linked_issue": "ISSUE-1",
            "notify": ["operator-role", "p000-queue"],
        }
        notify_task_band_event(task_p1_ev, state_ev)
        notify_task_band_event(task_p1_ev, state_ev)
        p1_events = [
            r for r in event_records()
            if r.get("event") == "p1_created_notify_p0" and r.get("task_id") == "ev-p1-notify"
        ]
        assert len(p1_events) == 1, f"P100 creation event not deduplicated: {p1_events}"
        assert p1_events[0]["band"] == "P100-P199"
        assert p1_events[0]["requester"] == "operator-role"
        assert p1_events[0]["notify_targets"] == ["operator-role", "p000-queue"]
        assert p1_events[0]["delivery"]["status"] == "sent"
        assert "p1_created_notify_p0:ev-p1-notify" in state_ev["notifications"]

        state_ev2 = {
            "tasks": {
                "ev-p1-related": {
                    "priority": "P100",
                    "linked_issue": "ISSUE-2",
                    "requester": "future-requester",
                    "repo": "nixos",
                }
            },
            "notifications": {},
            "seen_tasks": {},
        }
        task_p2_ev = {
            "id": "ev-p2-notify",
            "repo": "nixos",
            "priority": "P200",
            "linked_issue": "ISSUE-2",
            "requester": "wish-requester",
            "notify": "future-requester",
            "task": "testing feature request",
        }
        notify_task_band_event(task_p2_ev, state_ev2)
        notify_task_band_event(task_p2_ev, state_ev2)
        p2_events = [
            r for r in event_records()
            if r.get("event") == "p2_feature_request_notify_p1" and r.get("task_id") == "ev-p2-notify"
        ]
        assert len(p2_events) == 1, f"P200 creation event not deduplicated: {p2_events}"
        assert p2_events[0]["band"] == "P200-P999"
        assert p2_events[0]["related_task_id"] == "ev-p1-related"
        assert p2_events[0]["related_priority"] == "P100"
        assert p2_events[0]["requester"] == "future-requester"
        task_p2_ev["task"] = "testing feature request updated"
        notify_task_band_event(task_p2_ev, state_ev2)
        p2_events = [
            r for r in event_records()
            if r.get("event") == "p2_feature_request_notify_p1" and r.get("task_id") == "ev-p2-notify"
        ]
        assert len(p2_events) == 2, f"P200 update did not emit a new event: {p2_events}"

        state_ev3 = {"tasks": {}, "notifications": {}, "seen_tasks": {}}
        private_token = "tok_" + "a" * 40
        task_sanitize = {
            "id": "ev-sanitize",
            "repo": "nixos",
            "priority": "P100",
            "requester": "person@private.example",
            "origin": "https://private.example/path?token=abc",
            "linked_issue": private_token,
            "notify": ["https://private.example/cb?x=1", "person@private.example", "operator-role"],
        }
        notify_task_band_event(task_sanitize, state_ev3)
        sanitize_records = [r for r in event_records() if r.get("task_id") == "ev-sanitize"]
        assert len(sanitize_records) == 1
        sanitize_text = json.dumps(sanitize_records[0])
        assert "private.example" not in sanitize_text, "private URL/email leaked into event"
        assert private_token not in sanitize_text, "secret-like metadata leaked into event"
        assert "<redacted>" in sanitize_text and "operator-role" in sanitize_text

        os.environ["FAKE_NOTIFY_EXIT"] = "1"
        try:
            bare_nf, task_nf, state_nf, record_nf, _job_nf = run_case(
                "notify-failure-isolation",
                "success",
                task_patch={"priority": "P100", "requester": "operator-role"},
            )
        finally:
            os.environ["FAKE_NOTIFY_EXIT"] = "0"
        entry_nf = state_nf["tasks"][task_nf["id"]]
        assert entry_nf["status"] == "done", f"notification failure rolled back task: {entry_nf}"
        assert record_count(record_nf) == 1
        nf_events = [
            r for r in event_records()
            if r.get("event") == "p1_created_notify_p0" and r.get("task_id") == task_nf["id"]
        ]
        assert len(nf_events) == 1
        assert nf_events[0]["delivery"]["status"] == "failed"
        nf_head = subprocess.run(
            ["git", "--git-dir", str(bare_nf), "rev-parse", entry_nf["branch"]],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()
        assert nf_head == entry_nf["commit"]

        state_ev4 = {
            "tasks": {
                "ev-p1-future": {
                    "status": "done",
                    "priority": "P100",
                    "repo": "nixos",
                    "requester": "future-requester",
                    "linked_issue": "ISSUE-77",
                }
            },
            "notifications": {},
            "seen_tasks": {},
        }
        p0_merge_task = {
            "id": "ev-p0-merge",
            "repo": "nixos",
            "priority": "P000",
            "promoted_from": "ev-p1-future",
            "requester": "operator-role",
        }
        cfg_dummy = GitConfig(
            endpoint="",
            psk="",
            previous_psk="",
            psk_file=work / "unused-psk",
            previous_psk_file=None,
            github=True,
        )
        maybe_notify_p1_in_p0_merge(
            p0_merge_task,
            state_ev4,
            "deadbeef",
            "main",
            work,
            cfg_dummy,
            work / "unused-askpass",
        )
        maybe_notify_p1_in_p0_merge(
            p0_merge_task,
            state_ev4,
            "deadbeef",
            "main",
            work,
            cfg_dummy,
            work / "unused-askpass",
        )
        merge_events = [
            r for r in event_records()
            if r.get("event") == "p1_included_in_p0_merge_notify_requester"
            and r.get("task_id") == "ev-p0-merge"
        ]
        assert len(merge_events) == 1, f"P1-in-P0 merge event not deduplicated: {merge_events}"
        assert merge_events[0]["band"] == "P000-P099"
        assert merge_events[0]["related_task_id"] == "ev-p1-future"
        assert merge_events[0]["related_priority"] == "P100"
        assert merge_events[0]["requester"] == "future-requester"

        # Post-check uses max and gates the push; validation uses high and gates push.
        os.environ["FAKE_PI_POSTCHECK"] = "reject"
        try:
            bare_pc, task_pc, state_pc, record_pc, job_pc = run_case(
                "postcheck-reject", "success"
            )
        finally:
            os.environ["FAKE_PI_POSTCHECK"] = "0"
        entry_pc = state_pc["tasks"][task_pc["id"]]
        assert entry_pc["status"] == "failed", f"post-check reject allowed: {entry_pc}"
        assert "post-check rejected" in entry_pc.get("error", "")
        assert (job_pc / "postcheck.json").is_file()
        assert record_count(record_pc) == len(THINKING_LADDER)
        log_pc = (job_pc / "worker.log").read_text(encoding="utf-8")
        assert "attempt 1/3 level=off" in log_pc and "level=max" in log_pc
        remote_subjects_pc = subprocess.run(
            ["git", "--git-dir", str(bare_pc), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert not any(subj.startswith("solution:") for subj in remote_subjects_pc)
        assert [t["id"] for t in json.loads(read_bare_text(bare_pc, "agent-queue/queue.json"))["tasks"]] == [
            task_pc["id"],
            keep_task["id"],
        ], "post-check-rejected queue task was removed"

        os.environ["FAKE_PI_VALIDATE"] = "reject"
        try:
            bare_vr, task_vr, state_vr, record_vr, job_vr = run_case(
                "validate-reject", "success"
            )
        finally:
            os.environ["FAKE_PI_VALIDATE"] = "0"
        entry_vr = state_vr["tasks"][task_vr["id"]]
        assert entry_vr["status"] == "failed", f"validation reject allowed: {entry_vr}"
        assert "pre-prod validation failed" in entry_vr.get("error", "")
        assert (job_vr / "postcheck.json").is_file()
        assert (job_vr / "validation.json").is_file()
        assert record_count(record_vr) == len(THINKING_LADDER)
        log_vr = (job_vr / "worker.log").read_text(encoding="utf-8")
        assert "attempt 1/3 level=off" in log_vr and "level=max" in log_vr
        remote_subjects_vr = subprocess.run(
            ["git", "--git-dir", str(bare_vr), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert not any(subj.startswith("solution:") for subj in remote_subjects_vr)
        assert [t["id"] for t in json.loads(read_bare_text(bare_vr, "agent-queue/queue.json"))["tasks"]] == [
            task_vr["id"],
            keep_task["id"],
        ], "validation-rejected queue task was removed"

        # Validator ok without observed evidence/commands must not pass.
        saved_ladder_ve = THINKING_LADDER
        THINKING_LADDER = ["off"]
        os.environ["FAKE_PI_VALIDATE"] = "empty"
        try:
            bare_ve, task_ve, state_ve, _record_ve, job_ve = run_case(
                "validate-empty-evidence", "success"
            )
        finally:
            os.environ["FAKE_PI_VALIDATE"] = "0"
            THINKING_LADDER = saved_ladder_ve
        entry_ve = state_ve["tasks"][task_ve["id"]]
        assert entry_ve["status"] == "failed"
        assert "empty evidence" in entry_ve.get("error", ""), entry_ve
        assert (job_ve / "validation.json").is_file()
        remote_subjects_ve = subprocess.run(
            ["git", "--git-dir", str(bare_ve), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert not any(subj.startswith("solution:") for subj in remote_subjects_ve)

        # P100 always runs the pre-prod validation agent before its push, even
        # when postcheck.needs_validation is false, and records executed
        # check evidence (acceptance_commands + run-all-tests.sh + validator).
        saved_ladder_pv = THINKING_LADDER
        THINKING_LADDER = ["off"]
        os.environ["FAKE_PI_NEEDS_VALIDATION"] = "0"
        try:
            bare_pv, task_pv, state_pv, record_pv, job_pv = run_case(
                "p100-always-validate",
                "success",
                task_patch={
                    "id": "goal-p100-always-validate",
                    "priority": "P100",
                    "acceptance_commands": ["python3 -B -c \"import pathlib; assert pathlib.Path('solution-s1.txt').is_file()\""],
                },
                extra_files={"run-all-tests.sh": "#!/bin/bash\nset -e\necho run-all-tests ran\n"},
            )
        finally:
            os.environ["FAKE_PI_NEEDS_VALIDATION"] = "0"
            THINKING_LADDER = saved_ladder_pv
        entry_pv = state_pv["tasks"][task_pv["id"]]
        assert entry_pv["status"] == "done", f"P100 always-validate task failed: {entry_pv.get('error')} log={ (job_pv / 'worker.log').read_text(encoding='utf-8')[-1500:] }"
        assert entry_pv["postcheck"]["needs_validation"] is False
        assert entry_pv["validation"]["ok"] is True and entry_pv["validation"]["commands"]
        checks_pv = json.loads((job_pv / "checks.json").read_text(encoding="utf-8"))
        acc_pv = checks_pv["acceptance"]
        assert acc_pv["ok"] is True, acc_pv
        names_pv = [item["name"] for item in acc_pv["checks"]]
        assert "run-all-tests.sh" in names_pv, names_pv
        assert any(n.startswith("acceptance_command:") for n in names_pv), names_pv
        assert all(item["returncode"] == 0 for item in acc_pv["checks"]), acc_pv
        prompt_pv = (job_pv / "validate-prompt.md").read_text(encoding="utf-8")
        assert "## Task acceptance commands" in prompt_pv
        assert "python3 -B -c" in prompt_pv
        assert "bash run-all-tests.sh" in prompt_pv
        assert "docs-only" in prompt_pv and "not applied" in prompt_pv
        pv_phase = [
            e
            for e in [
                json.loads(line)
                for line in phase_record.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
            if e.get("phase") == "validate" and e.get("cwd") == str(job_pv / "repo")
        ]
        assert pv_phase, "P100 validation agent was not invoked"
        assert bare_ref_contains(bare_pv, entry_pv["commit"], f"preprod/{task_pv['id']}")
        assert bare_queue_ids(bare_pv) == [keep_task["id"]], (
            "P100 validation-passed task queue entry was not consumed"
        )

        # Failing acceptance_commands fail closed: no push, queue retained.
        saved_ladder_fa = THINKING_LADDER
        THINKING_LADDER = ["off"]
        try:
            bare_fa, task_fa, state_fa, record_fa, job_fa = run_case(
                "acceptance-command-fail",
                "success",
                task_patch={
                    "acceptance_commands": [
                        "python3 -B -c \"import sys; print('acceptance boom'); sys.exit(3)\""
                    ]
                },
            )
        finally:
            THINKING_LADDER = saved_ladder_fa
        entry_fa = state_fa["tasks"][task_fa["id"]]
        assert entry_fa["status"] == "failed", entry_fa
        assert "deterministic" in entry_fa.get("error", "") or "acceptance" in entry_fa.get("error", ""), entry_fa.get("error")
        assert not any(s.startswith("solution:") for s in bare_subjects(bare_fa)), (
            "failing acceptance_commands still pushed"
        )
        assert bare_queue_ids(bare_fa) == [task_fa["id"], keep_task["id"]], (
            "failing acceptance_commands consumed the queue entry"
        )
        acc_fa = json.loads((job_fa / "checks.json").read_text(encoding="utf-8"))["acceptance"]
        assert acc_fa["ok"] is False
        assert any("acceptance boom" in item["output"] for item in acc_fa["checks"]), acc_fa
        assert not (job_fa / "validation.json").exists(), (
            "validation ran despite failing acceptance_commands"
        )

        # Failing bash run-all-tests.sh when present also blocks push/consume.
        saved_ladder_fr = THINKING_LADDER
        THINKING_LADDER = ["off"]
        try:
            bare_fr2, task_fr2, state_fr2, record_fr2, job_fr2 = run_case(
                "run-all-tests-fail",
                "success",
                extra_files={"run-all-tests.sh": "#!/bin/bash\necho run-all-tests boom >&2\nexit 4\n"},
            )
        finally:
            THINKING_LADDER = saved_ladder_fr
        entry_fr2 = state_fr2["tasks"][task_fr2["id"]]
        assert entry_fr2["status"] == "failed", entry_fr2
        assert "deterministic" in entry_fr2.get("error", "") or "acceptance" in entry_fr2.get("error", ""), entry_fr2.get("error")
        assert not any(s.startswith("solution:") for s in bare_subjects(bare_fr2)), (
            "failing run-all-tests.sh still pushed"
        )
        assert bare_queue_ids(bare_fr2) == [task_fr2["id"], keep_task["id"]], (
            "failing run-all-tests.sh consumed the queue entry"
        )
        acc_fr2 = json.loads((job_fr2 / "checks.json").read_text(encoding="utf-8"))["acceptance"]
        ra_fr2 = [item for item in acc_fr2["checks"] if item["name"] == "run-all-tests.sh"]
        assert ra_fr2 and ra_fr2[0]["returncode"] == 4 and "run-all-tests boom" in ra_fr2[0]["output"]

        # Repo glob specs: exact names and prefix*suffix names allowed; bare `*`
        # and any other invalid glob are rejected fail-closed.
        assert validate_repo_spec("nixos") == "exact"
        assert validate_repo_spec("network-*") == "glob"
        assert is_wildcard_repo("network-*") is True and is_wildcard_repo("nixos") is False
        for bad_repo in ("*", "**", "a*b*c", "net work-*", "net/*", "net* /x", "", " nixos", "net* "):
            try:
                validate_repo_spec(bad_repo)
                raise AssertionError(f"invalid repo glob accepted: {bad_repo!r}")
            except GoalRejected:
                pass

        # Mock GitHub owner listing on loopback for wildcard repo discovery.
        gh_state: dict = {
            "repos": [
                {"name": "network-core", "private": False, "default_branch": "main", "description": "core router", "topics": ["network"]},
                {"name": "network-ui", "private": False, "default_branch": "main", "description": "web ui"},
                {"name": "network-secret", "private": True, "default_branch": "main", "description": "private"},
                {"name": "nixos", "private": False, "default_branch": "main", "description": "unrelated"},
                {"name": "other-tool", "private": False, "default_branch": "main", "description": "unrelated"},
            ],
            "auth": [],
        }

        class GhHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                auth = self.headers.get("Authorization", "")
                gh_state["auth"].append(auth)
                path = self.path.split("?", 1)[0]
                if path == "/users/owner/repos":
                    body = json.dumps(gh_state["repos"]).encode()
                    code = 200
                else:
                    body = b"not found"
                    code = 404
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_args: object) -> None:
                return

        gh_server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), GhHandler)
        gh_thread = threading.Thread(target=gh_server.serve_forever, daemon=True)
        gh_thread.start()
        saved_github_url = GITHUB_API_URL
        GITHUB_API_URL = f"http://127.0.0.1:{gh_server.server_address[1]}"
        saved_ladder_wc = THINKING_LADDER
        THINKING_LADDER = ["off"]
        try:
            # Discovery excludes private/unrelated before indexing; the repo-index
            # LLM selects several public repos that each get their own branch.
            for mirror_name, text in (
                ("network-core", "# network-core\n" + "README-CORE-SENTINEL\n"),
                ("network-ui", "# network-ui\nREADME-UI-SENTINEL\n"),
                ("network-secret", "PRIVATE-SENTINEL\n"),
            ):
                mdir = mirror_root / mirror_name
                if mdir.exists():
                    shutil.rmtree(mdir)
                mdir.mkdir(parents=True)
                subprocess.run(["git", "init", "-q", str(mdir)], env=bare_env, check=True)
                (mdir / "README.md").write_text(text, encoding="utf-8")
                (mdir / "AGENTS.md").write_text(f"AGENTS-{mirror_name}\n", encoding="utf-8")
                (mdir / "top-level.txt").write_text("top\n", encoding="utf-8")
            repo_select_file.write_text(
                json.dumps({"selected_repos": ["network-core", "network-ui"], "reason": "network task"}),
                encoding="utf-8",
            )
            wc_task = dict(goal_task_base)
            wc_task.update({
                "id": "wc-multi",
                "repo": "network-*",
                "priority": "P100",
                "branch": "preprod/wc-multi",
                "acceptance_commands": ["test -f solution-s1.txt"],
            })
            wc_keep = dict(keep_task, id="wc-keep")
            bare_queue, root_queue = make_goal_repo(
                "wc-queue",
                [wc_task, wc_keep],
                docs=selftest_docs,
                repo_name="nixos",
                tasks_ref="main",
                base_branch="main",
            )
            for repo_name in ("network-core", "network-ui"):
                new_bare, _r = make_goal_repo(
                    f"wc-seed-{repo_name}", [], docs=selftest_docs, repo_name=repo_name
                )
                new_bare = new_bare.rename(root_queue / "owner" / f"{repo_name}.git")
                subprocess.run(
                    ["git", "--git-dir", str(new_bare), "symbolic-ref", "HEAD", "refs/heads/main"],
                    env=bare_env, check=True,
                )
            GIT_URL_FILE.write_text(root_queue.as_uri() + "\n", encoding="utf-8")
            os.environ["FAKE_PI_MODE"] = "success"
            wc_record = work / "record-wc-multi.jsonl"
            os.environ["FAKE_PI_RECORD"] = str(wc_record)
            wc_state: dict = {"tasks": {}}
            wc_job = work / "job-wc-multi"
            run_task(wc_task, wc_state, job_dir=wc_job, from_queue=True)
            wc_entry = wc_state["tasks"][wc_task["id"]]
            assert wc_entry["status"] == "done", f"wildcard task failed: {wc_entry.get('error')} {wc_entry.get('repo_results')}"
            assert wc_entry["selected_repos"] == ["network-core", "network-ui"], wc_entry
            assert set(wc_entry["repo_commits"]) == {"network-core", "network-ui"}, wc_entry
            index_wc = json.loads((wc_job / "repo-index.json").read_text(encoding="utf-8"))
            indexed_names = sorted(item["name"] for item in index_wc["repos"])
            assert indexed_names == ["network-core", "network-ui"], indexed_names
            assert index_wc["excluded_private"] == ["network-secret"]
            assert index_wc["repos"] and all(
                item["name"] != "network-secret" and "private" not in json.dumps(item.get("description", "")).lower()
                for item in index_wc["repos"]
            ), "private repo metadata entered indexed repos"
            assert "private" not in json.dumps(index_wc["repos"]), "private repo leaked into indexed repos"
            assert "PRIVATE-SENTINEL" not in json.dumps(index_wc), "private mirror content leaked into index"
            assert "nixos" not in json.dumps(index_wc["repos"]) and "other-tool" not in json.dumps(index_wc["repos"])
            core_index = [i for i in index_wc["repos"] if i["name"] == "network-core"][0]
            assert core_index["files"]["README.md"].startswith("# network-core")
            assert "README-CORE-SENTINEL" in core_index["files"]["README.md"]
            assert "AGENTS-network-core" in core_index["files"]["AGENTS.md"]
            assert "top-level.txt" in core_index["top_level_files"]
            assert core_index["description"] == "core router"
            sel_wc = json.loads((wc_job / "repo-selection.json").read_text(encoding="utf-8"))
            assert sel_wc["selected_repos"] == ["network-core", "network-ui"]
            assert gh_state["auth"] and all(
                auth == "Bearer selftest-gh-token" for auth in gh_state["auth"]
            ), f"gh token not used for discovery: {[a[:12] for a in gh_state["auth"]]}"
            assert active_psk not in json.dumps(gh_state["auth"]), (
                "internal forge PSK leaked into GitHub discovery"
            )
            assert not (root_queue / "owner" / "network-secret.git").exists(), "private repo was touched/cloned"
            assert not (work / "job-wc-multi" / "repos" / "network-secret").exists()
            for repo_name in ("network-core", "network-ui"):
                r_bare = root_queue / "owner" / f"{repo_name}.git"
                branch_name = f"preprod/wc-multi-{repo_name}"
                commit = wc_entry["repo_commits"][repo_name]
                assert bare_ref_contains(r_bare, commit, branch_name), (
                    f"{repo_name} commit not pushed to its own branch"
                )
                assert read_bare_ref_text(r_bare, branch_name, "solution-s1.txt") == "work\n"
                subj = bare_subjects(r_bare, branch_name)
                assert any(s.startswith("solution:") for s in subj), subj
                assert not any(s.startswith("solution:") for s in bare_subjects(r_bare, "main")), (
                    f"{repo_name} solution pushed to main"
                )
                assert bare_ref_contains(r_bare, commit, "main") is False
            # queue entry consumed exactly once on its queue branch after all succeeded
            _wc_q = subprocess.run(["git", "--git-dir", str(root_queue / "owner" / "nixos.git"), "show", "main:agent-queue/queue.json"], env=bare_env, text=True, capture_output=True)
            assert _wc_q.returncode == 0, (
                "wc main queue unreadable: " + _wc_q.stderr[:300]
                + " refs=" + subprocess.run(["git", "--git-dir", str(root_queue / "owner" / "nixos.git"), "for-each-ref"], env=bare_env, text=True, capture_output=True).stdout[:500]
            )
            assert wc_task["id"] not in _wc_q.stdout, (
                "queue entry not consumed after all repos succeeded"
            )
            assert "wc-keep" in _wc_q.stdout
            wc_worker_log = (wc_job / "worker.log").read_text(encoding="utf-8")
            assert "repo-index: pattern=network-*" in wc_worker_log
            assert "repo-selection: selected=network-core,network-ui" in wc_worker_log
            wc_phases = [
                json.loads(line)
                for line in phase_record.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
            repo_index_phases = [e for e in wc_phases if e.get("phase") == "repo-index"]
            assert repo_index_phases, "repo-index LLM phase did not run"
            assert repo_index_phases[-1]["prompt_has_index"] and repo_index_phases[-1]["prompt_has_task"]
            assert repo_index_phases[-1]["argv"][repo_index_phases[-1]["argv"].index("--model") + 1] == "deepseek-flash"
            assert not repo_index_phases[-1]["writes_repo"]
            assert wc_record.read_text(encoding="utf-8").count("\n") == 2, "each selected repo must run its own segment"
            assert len([p for p in wc_phases if p.get("phase") == "validate"]) >= 2

            # LLM selection fails closed on empty, unknown and private selections.
            for label, selection_obj in (
                ("empty", {"selected_repos": [], "reason": "none"}),
                ("unknown", {"selected_repos": ["network-unknown"], "reason": "x"}),
                ("private", {"selected_repos": ["network-secret"], "reason": "x"}),
            ):
                repo_select_file.write_text(json.dumps(selection_obj), encoding="utf-8")
                sel_task = dict(wc_task)
                sel_task["id"] = f"wc-sel-{label}"
                sel_keep = dict(keep_task, id="wc-keep")
                make_goal_repo(
                    f"wc-sel-{label}",
                    [sel_task, sel_keep],
                    docs=selftest_docs,
                    tasks_ref="main",
                    base_branch="main",
                )
                sel_state: dict = {"tasks": {}}
                sel_job = work / f"job-wc-sel-{label}"
                before_records = record_count(work / "record-wc-multi.jsonl")
                run_task(sel_task, sel_state, job_dir=sel_job, from_queue=True)
                sel_entry = sel_state["tasks"][sel_task["id"]]
                assert sel_entry["status"] == "failed", f"{label} selection accepted: {sel_entry}"
                assert "repo-selection rejected" in sel_entry.get("error", ""), sel_entry
                assert sel_entry.get("queue_retained") is True
                assert not (sel_job / "repo-selection.json").exists()
                assert record_count(work / "record-wc-multi.jsonl") == before_records, (
                    f"{label} selection launched repo execution"
                )
                assert sel_task["id"] in read_bare_text(
                    work / f"goal-remotes-wc-sel-{label}" / "owner" / "nixos.git",
                    "agent-queue/queue.json",
                )

            # Partial failure: first selected repo succeeds, second fails its
            # acceptance_commands -> queue entry retained, failing repo named.
            repo_select_file.write_text(
                json.dumps({"selected_repos": ["network-core", "network-ui"], "reason": "network task"}),
                encoding="utf-8",
            )
            pf_task = dict(wc_task)
            pf_task.update({
                "id": "wc-partial-fail",
                "acceptance_commands": [
                    "sh -c 'case \"$(pwd)\" in *wc-partial-fail/repos/network-ui*) exit 5;; *) exit 0;; esac'"
                ],
            })
            make_goal_repo(
                "wc-partial-fail",
                [pf_task, dict(keep_task, id="wc-keep")],
                docs=selftest_docs,
                tasks_ref="main",
                base_branch="main",
            )
            pf_root = work / "goal-remotes-wc-partial-fail"
            for repo_name in ("network-core", "network-ui"):
                _pb, _pr = make_goal_repo(
                    f"wc-partial-src-{repo_name}", [], docs=selftest_docs, repo_name=repo_name
                )
                shutil.move(str(_pb), str(pf_root / "owner" / f"{repo_name}.git"))
            GIT_URL_FILE.write_text(pf_root.as_uri() + "\n", encoding="utf-8")
            pf_state: dict = {"tasks": {}}
            pf_job = work / "job-wc-partial-fail"
            run_task(pf_task, pf_state, job_dir=pf_job, from_queue=True)
            pf_entry = pf_state["tasks"][pf_task["id"]]
            assert pf_entry["status"] == "failed", f"partial failure reported done: {pf_entry}"
            assert "network-ui" in pf_entry.get("error", ""), pf_entry
            assert pf_entry.get("queue_retained") is True
            assert "network-core" in pf_entry.get("repo_commits", {}), pf_entry
            assert "network-ui" not in pf_entry.get("repo_commits", {}), pf_entry
            assert pf_task["id"] in read_bare_text(
                pf_root / "owner" / "nixos.git", "agent-queue/queue.json"
            ), "partial failure consumed the queue entry"
            assert not any(
                s.startswith("chore(agent-queue): consume")
                for s in bare_subjects(pf_root / "owner" / "nixos.git", "main")
            ), "partial failure pushed queue consumption"
            assert "failed on branch preprod/wc-multi-network-ui" in (pf_job / "worker.log").read_text(encoding="utf-8")
        finally:
            GITHUB_API_URL = saved_github_url
            THINKING_LADDER = saved_ladder_wc
            os.environ["FAKE_PI_REPO_SELECT"] = ""
            repo_select_file.unlink(missing_ok=True)
            gh_server.shutdown()
            gh_server.server_close()

        # Segment queue grabber executes multiple segments in parallel lanes and
        # integrates both commits into one verified push.
        saved_ladder = THINKING_LADDER
        THINKING_LADDER = ["low"]
        os.environ["FAKE_PI_SEGMENTS"] = "2"
        try:
            bare_ms, task_ms, state_ms, record_ms, job_ms = run_case(
                "multi-segment", "success", task_patch={"subagents": True}
            )
        finally:
            os.environ["FAKE_PI_SEGMENTS"] = "1"
            THINKING_LADDER = saved_ladder
        entry_ms = state_ms["tasks"][task_ms["id"]]
        assert entry_ms["status"] == "done", f"multi-segment failed: {entry_ms}"
        assert entry_ms.get("segments") == ["s1", "s2"]
        assert record_count(record_ms) == 2, "segment workers did not execute both segments"
        assert bare_ref_contains(bare_ms, entry_ms["commit"])
        assert read_bare_text(bare_ms, "solution-s1.txt") == "work\n"
        assert read_bare_text(bare_ms, "solution-s2.txt") == "work\n"

        # subagents=false collapses planner output to exactly one segment even
        # on retries; the original plan stays in segments-planned.json.
        os.environ["FAKE_PI_SEGMENTS"] = "3"
        try:
            bare_sc, task_sc, state_sc, record_sc, job_sc = run_case(
                "segment-collapse", "success"
            )
        finally:
            os.environ["FAKE_PI_SEGMENTS"] = "1"
        entry_sc = state_sc["tasks"][task_sc["id"]]
        assert entry_sc["status"] == "done", f"segment collapse failed: {entry_sc}"
        assert entry_sc.get("segments") == ["s1"], entry_sc.get("segments")
        assert record_count(record_sc) == 1
        planned = json.loads((job_sc / "segments-planned.json").read_text(encoding="utf-8"))
        assert len(planned) == 3

        # subagents=true lets the planner split on the first off attempt;
        # missing or non-boolean subagents fails closed.
        assert task_allows_subagents({"subagents": True}) is True
        assert task_allows_subagents({"subagents": False}) is False
        for bad_task in ({}, {"subagents": "true"}, {"subagents": 1}):
            try:
                task_allows_subagents(bad_task)
                raise AssertionError(f"invalid subagents accepted: {bad_task}")
            except GoalRejected:
                pass
        os.environ["FAKE_PI_SEGMENTS"] = "2"
        try:
            bare_sm, task_sm, state_sm, record_sm, job_sm = run_case(
                "explicit-subagents", "success", task_patch={"subagents": True}
            )
        finally:
            os.environ["FAKE_PI_SEGMENTS"] = "1"
        entry_sm = state_sm["tasks"][task_sm["id"]]
        assert entry_sm["status"] == "done", f"explicit subagents failed: {entry_sm}"
        assert entry_sm.get("segments") == ["s1", "s2"], entry_sm.get("segments")
        assert record_count(record_sm) == 2

        # Python parse errors in changed files spawn a high self-check agent.
        os.environ["FAKE_PI_BROKEN_PY"] = "1"
        try:
            bare_py, task_py, state_py, record_py, job_py = run_case(
                "python-parse-selfcheck", "success"
            )
        finally:
            os.environ["FAKE_PI_BROKEN_PY"] = "0"
        entry_py = state_py["tasks"][task_py["id"]]
        assert entry_py["status"] == "done", f"python parse self-check failed: {entry_py}"
        assert (job_py / "selfcheck-prompt.md").is_file()
        assert (job_py / "selfcheck-stdout.log").is_file()
        assert (job_py / "parse-selfcheck.json").is_file()
        selfcheck_info = json.loads((job_py / "parse-selfcheck.json").read_text(encoding="utf-8"))
        assert selfcheck_info["escape_hatch"] is True
        assert selfcheck_info["files"] == ["bad.py"]
        assert read_bare_text(bare_py, "bad.py") == "VALUE = 1\n"
        assert record_count(record_py) == 1
        log_py = (job_py / "worker.log").read_text(encoding="utf-8")
        assert "ESCAPE HATCH: python parse error(s) detected" in log_py
        assert "self-check agent with model=deepseek-flash thinking=high" in log_py or "thinking=high" in log_py
        selfcheck_subject = subprocess.run(
            ["git", "--git-dir", str(bare_py), "log", "--format=%s", "-n", "3", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout
        assert "fix(parse-selfcheck):" in selfcheck_subject

        # Deterministic Nix checks: fail at off level, repair with exact
        # evidence at the same level (not high), then verify targeted host
        # service derivations without building full host closures.
        original_check_runner = run_check_command
        check_calls: list[list[str]] = []

        def fake_check_runner(cmd, *, cwd, timeout, env_extra=None):
            check_calls.append(list(cmd))
            if cmd and cmd[0] in ("nixpkgs-fmt", "nix-instantiate"):
                p = Path(cwd) / "changed.nix"
                if p.is_file() and "broken" in p.read_text(encoding="utf-8"):
                    return subprocess.CompletedProcess(
                        cmd, 1, "", "selftest nix syntax failure"
                    )
                return subprocess.CompletedProcess(cmd, 0, "", "")
            if len(cmd) >= 2 and cmd[0] == "nix" and cmd[1] == "eval":
                return subprocess.CompletedProcess(
                    cmd,
                    0,
                    json.dumps(
                        {
                            "s-k3s-tau": {
                                "autopersist-sync": [
                                    "/nix/store/fake-autopersist-sync.drv"
                                ]
                            }
                        }
                    ),
                    "",
                )
            if len(cmd) >= 2 and cmd[0] == "nix-store" and cmd[1] == "--realise":
                return subprocess.CompletedProcess(cmd, 0, "selftest realised\n", "")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        globals()["run_check_command"] = fake_check_runner
        os.environ["FAKE_PI_DETERMINISTIC"] = "1"
        try:
            bare_dc, task_dc, state_dc, record_dc, job_dc = run_case(
                "deterministic-repair",
                "success",
                task_patch={
                    "task": (
                        "Fix the build failure for s-k3s-tau and s-k3s-sigma "
                        "reported by unit-script-autopersist-sync-start.drv."
                    ),
                    "acceptance": "Show deterministic checks pass and push to main.",
                    "verify_units": ["autopersist-sync"],
                },
            )
        finally:
            globals()["run_check_command"] = original_check_runner
            os.environ.pop("FAKE_PI_DETERMINISTIC", None)
            os.environ.pop("FAKE_PI_DETERMINISTIC_STILL_BROKEN", None)
        entry_dc = state_dc["tasks"][task_dc["id"]]
        assert entry_dc["status"] == "done", f"deterministic repair failed: {entry_dc}"
        checks_dc = json.loads((job_dc / "checks.json").read_text(encoding="utf-8"))
        assert checks_dc["ok"] is True, checks_dc
        assert "s-k3s-tau" in checks_dc["hosts"] and "s-k3s-sigma" in checks_dc["hosts"]
        assert "autopersist-sync" in checks_dc["units"]
        assert (job_dc / "deterministic-check.json").is_file()
        assert (job_dc / "deterministic-repair-prompt.md").is_file()
        repair_dc = json.loads((job_dc / "deterministic-check.json").read_text(encoding="utf-8"))
        assert repair_dc["thinking"] == "off"
        assert read_bare_text(bare_dc, "changed.nix") == "{ }\n"
        assert any(call[:2] == ["nix", "eval"] for call in check_calls), check_calls
        assert any(call[:2] == ["nix-store", "--realise"] for call in check_calls), check_calls
        log_dc = (job_dc / "worker.log").read_text(encoding="utf-8")
        assert "deterministic checks failed" in log_dc
        assert "deterministic repair commit=" in log_dc

        # A deterministic failure that survives repair skips duplicate
        # same-level retries instead of burning the whole off block again.
        saved_ladder_dc = THINKING_LADDER
        THINKING_LADDER = ["off", "off", "low"]
        globals()["run_check_command"] = fake_check_runner
        os.environ["FAKE_PI_DETERMINISTIC"] = "1"
        os.environ["FAKE_PI_DETERMINISTIC_STILL_BROKEN"] = "1"
        try:
            bare_df, task_df, state_df, record_df, job_df = run_case(
                "deterministic-failure",
                "success",
                task_patch={
                    "task": "Fix s-k3s-tau unit-script-autopersist-sync-start.drv failure.",
                    "acceptance": "Show deterministic checks pass and push to main.",
                    "verify_units": ["autopersist-sync"],
                },
            )
        finally:
            THINKING_LADDER = saved_ladder_dc
            globals()["run_check_command"] = original_check_runner
            os.environ.pop("FAKE_PI_DETERMINISTIC", None)
            os.environ.pop("FAKE_PI_DETERMINISTIC_STILL_BROKEN", None)
        entry_df = state_df["tasks"][task_df["id"]]
        assert entry_df["status"] == "failed"
        assert "deterministic check failed" in entry_df.get("error", "")
        assert record_count(record_df) == 2, f"duplicate off retry was not skipped: {record_count(record_df)}"
        log_df = (job_df / "worker.log").read_text(encoding="utf-8")
        assert "skipping duplicate level=off" in log_df
        remote_subjects_df = subprocess.run(
            ["git", "--git-dir", str(bare_df), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert not any(subj.startswith("solution:") for subj in remote_subjects_df)

        # Missing push: task disables push; commit exists locally but not remote.
        bare_mp, task_mp, state_mp, record_mp, job_mp = run_case(
            "missing-push", "success", task_patch={"push": False}
        )
        entry_mp = state_mp["tasks"][task_mp["id"]]
        assert entry_mp["status"] == "failed"
        assert "mandatory git push" in entry_mp["error"]
        local_mp_head = subprocess.run(
            ["git", "-C", str(job_mp / "repo"), "rev-parse", "HEAD"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()
        assert local_mp_head != bare_head(bare_mp), "unsuccessful push must not land"
        assert [t["id"] for t in json.loads(read_bare_text(bare_mp, "agent-queue/queue.json"))["tasks"]] == [
            task_mp["id"],
            keep_task["id"],
        ], "untested/unpushed queue task was removed"
        assert record_count(record_mp) == 1
        assert (job_mp / "goal.md").is_file() and (job_mp / "segments/s1/rpc-events.jsonl").is_file()

        # Remote mismatch: push succeeds but remote hook rolls main back so the
        # remote branch does not contain the solution commit.
        def install_mismatch_hook(bare_path: Path) -> None:
            hook = bare_path / "hooks" / "post-receive"
            hook.write_text(
                "#!/bin/sh\n"
                "while read old new ref; do\n"
                "  subj=$(git log -1 --pretty=%s \"$new\" 2>/dev/null || true)\n"
                "  case \"$subj\" in\n"
                "    solution:*) git update-ref \"$ref\" \"$old\" \"$new\" ;;\n"
                "  esac\n"
                "done\n",
                encoding="utf-8",
            )
            hook.chmod(0o755)

        bare_rm, task_rm, state_rm, record_rm, job_rm = run_case(
            "remote-mismatch",
            "success",
            setup=install_mismatch_hook,
        )
        entry_rm = state_rm["tasks"][task_rm["id"]]
        assert entry_rm["status"] == "failed", f"remote mismatch should fail: {entry_rm}"
        assert "does not contain solution commit" in entry_rm["error"]
        local_rm_head = subprocess.run(
            ["git", "-C", str(job_rm / "repo"), "rev-parse", "HEAD"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()
        assert local_rm_head != bare_head(bare_rm)
        assert [t["id"] for t in json.loads(read_bare_text(bare_rm, "agent-queue/queue.json"))["tasks"]] == [
            task_rm["id"],
            keep_task["id"],
        ], "queue task was removed despite remote verification failure"
        assert record_count(record_rm) == 1

        # A queue-consume push failure after the solution push must leave a
        # failed state with a finish time (cooldown retry), not pop the entry
        # and immediately relaunch the task in a tight loop.
        def install_consume_fail_hook(bare_path: Path) -> None:
            hook = bare_path / "hooks" / "pre-receive"
            hook.write_text(
                "#!/bin/sh\n"
                "while read old new ref; do\n"
                "  subj=$(git log -1 --pretty=%s \"$new\" 2>/dev/null || true)\n"
                "  case \"$subj\" in\n"
                "    chore\\(agent-queue\\):\\ consume\\ *) echo consume-rejected >&2; exit 1 ;;\n"
                "  esac\n"
                "done\n",
                encoding="utf-8",
            )
            hook.chmod(0o755)

        bare_cf, task_cf, state_cf, record_cf, job_cf = run_case(
            "consume-failure",
            "success",
            setup=install_consume_fail_hook,
        )
        entry_cf = state_cf["tasks"][task_cf["id"]]
        assert entry_cf["status"] == "failed", f"consume failure state wrong: {entry_cf}"
        assert "queue consume failed" in entry_cf.get("error", ""), entry_cf
        assert entry_cf.get("finished_at"), "consume failure missing finished_at cooldown"
        assert entry_cf.get("job_dir") == str(job_cf)
        assert task_retry_allowed(task_cf, entry_cf) is False, (
            "consume failure would relaunch before retry cooldown"
        )
        assert [t["id"] for t in json.loads(read_bare_text(bare_cf, "agent-queue/queue.json"))["tasks"]] == [
            task_cf["id"],
            keep_task["id"],
        ], "consume failure unexpectedly removed queue entry"
        assert record_count(record_cf) == 1
        cf_head = subprocess.run(
            ["git", "--git-dir", str(bare_cf), "rev-parse", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.strip()
        assert "chore(agent-queue): consume" not in subprocess.run(
            ["git", "--git-dir", str(bare_cf), "log", "-1", "--pretty=%s", cf_head],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout

        # Chunked RPC stdout must be reassembled into complete JSON lines even
        # when emissions arrive in fragments, without a reader thread/fd race.
        bare_ch, task_ch, state_ch, record_ch, job_ch = run_case(
            "chunked", "success-chunked"
        )
        entry_ch = state_ch["tasks"][task_ch["id"]]
        assert entry_ch["status"] == "done", f"chunked RPC task failed: {entry_ch}"
        assert record_count(record_ch) == 1
        assert [t["id"] for t in json.loads(
            read_bare_text(bare_ch, "agent-queue/queue.json")
        )["tasks"]] == [keep_task["id"]]

        # Timeout: fake pi sleeps past a short task-configurable timeout.
        started_t = time.monotonic()
        # Keep the task timeout above process-startup time under heavy load so
        # this exercises the segment RPC timeout, not a flaky translate timeout.
        bare_to, task_to, state_to, record_to, job_to = run_case(
            "timeout", "timeout", task_patch={"timeout_seconds": 3}
        )
        elapsed_t = time.monotonic() - started_t
        entry_to = state_to["tasks"][task_to["id"]]
        assert entry_to["status"] == "failed"
        assert "timed out" in entry_to["error"]
        assert elapsed_t < 30, f"timeout took too long: {elapsed_t}"
        assert (job_to / "worker.log").is_file()
        assert (job_to / "goal.md").is_file()
        assert (job_to / "segments/s1/rpc-events.jsonl").is_file()
        leaked_fds = []
        for fd_path in Path("/proc/self/fd").iterdir():
            try:
                target = str(fd_path.resolve())
            except OSError:
                continue
            if str(job_to) in target:
                leaked_fds.append(target)
        assert not leaked_fds, f"worker leaked job file descriptors: {leaked_fds}"
        assert record_count(record_to) == len(THINKING_LADDER)
        remote_queue_to = json.loads(
            read_bare_text(bare_to, "agent-queue/queue.json")
        )
        assert [t["id"] for t in remote_queue_to["tasks"]] == [
            task_to["id"],
            keep_task["id"],
        ], "untested timed-out queue task was removed"

        # Trivial/empty goal rejection: no pi launch, queue entry remains until
        # it has been tested, failure artifacts recorded.
        bare_tr, task_tr, state_tr, record_tr, job_tr = run_case(
            "trivial", "success", task_patch={"task": "   ", "acceptance": "  "}
        )
        entry_tr = state_tr["tasks"][task_tr["id"]]
        assert entry_tr["status"] == "failed"
        assert "goal rejected" in entry_tr["error"]
        assert record_count(record_tr) == 0, "trivial goal must not launch pi"
        assert (job_tr / "worker.log").is_file()
        remote_queue_tr = json.loads(
            read_bare_text(bare_tr, "agent-queue/queue.json")
        )
        assert [t["id"] for t in remote_queue_tr["tasks"]] == [
            task_tr["id"],
            keep_task["id"],
        ], "untested rejected queue task was removed"
        try:
            validate_goal_task(dict(goal_task_base, task="fix", acceptance="ok"))
            raise AssertionError("short trivial goal was not rejected")
        except GoalRejected:
            pass

        # Mandatory docs snapshot is refreshed from the checkout on every run.
        refresh_dir = work / "refresh-context-repo"
        for rel, text in selftest_docs.items():
            doc_path = refresh_dir / rel
            doc_path.parent.mkdir(parents=True, exist_ok=True)
            doc_path.write_text(text, encoding="utf-8")
        first_context, first_manifest = build_p0_context(refresh_dir)
        assert all(text in first_context for text in selftest_docs.values())
        assert [d["path"] for d in first_manifest] == list(P0_MANDATORY_DOCS)
        refreshed_rel = P0_MANDATORY_DOCS[0]
        refreshed_path = refresh_dir / refreshed_rel
        refreshed_path.write_text(
            "# refreshed\nDOC-SENTINEL::refreshed::v2\n", encoding="utf-8"
        )
        second_context, _second_manifest = build_p0_context(refresh_dir)
        assert "DOC-SENTINEL::refreshed::v2" in second_context
        assert selftest_docs[refreshed_rel] not in second_context

        # Missing any mandatory doc fails closed before pi is launched.
        for missing_rel in P0_MANDATORY_DOCS:
            partial_docs = {
                rel: text
                for rel, text in selftest_docs.items()
                if rel != missing_rel
            }
            case_name = "missing-" + missing_rel.replace("/", "-").replace(".", "-")
            bare_md, task_md, state_md, record_md, job_md = run_case(
                case_name, "success", docs=partial_docs
            )
            entry_md = state_md["tasks"][task_md["id"]]
            assert entry_md["status"] == "failed", (
                f"missing doc {missing_rel} did not fail closed: {entry_md}"
            )
            assert "mandatory P0 doc" in entry_md.get("error", "")
            assert missing_rel in entry_md.get("error", "")
            assert record_count(record_md) == 0, (
                f"pi launched despite missing doc {missing_rel}"
            )
            assert not (job_md / "p0-context.md").exists()
            remote_queue_md = json.loads(
                read_bare_text(bare_md, "agent-queue/queue.json")
            )
            assert [t["id"] for t in remote_queue_md["tasks"]] == [
                task_md["id"],
                keep_task["id"],
            ], "queue task was removed before the mandatory-doc test ran"

        # Non-nixos task repos receive the mandatory P0 docs snapshot from
        # the nixos queue checkout instead of failing as missing docs.
        bare_fr, task_fr, state_fr, record_fr, job_fr = run_case(
            "foreign-repo",
            "success",
            task_patch={"repo": "other"},
            extra_repo="other",
        )
        entry_fr = state_fr["tasks"][task_fr["id"]]
        assert entry_fr["status"] == "done", f"foreign repo task failed: {entry_fr}"
        context_fr = (job_fr / "p0-context.md").read_text(encoding="utf-8")
        for rel, text in selftest_docs.items():
            assert text in context_fr, f"foreign repo context missing {rel}"
        assert [d["path"] for d in entry_fr.get("context_docs", [])] == list(
            P0_MANDATORY_DOCS
        )
        assert record_count(record_fr) == 1
        other_bare = job_fr.parent / "goal-remotes-foreign-repo" / "owner" / "other.git"
        other_subjects = subprocess.run(
            ["git", "--git-dir", str(other_bare), "log", "--format=%s", "main"],
            env=bare_env,
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        assert any(subj.startswith("solution:") for subj in other_subjects)

        # A trigger task for a non-nixos repository also receives the
        # mandatory P0 docs snapshot from the nixos queue checkout.
        trigger_foreign_dir = work / "trigger-goals-foreign"
        trigger_foreign_dir.mkdir(parents=True, exist_ok=True)
        trigger_foreign_source = trigger_foreign_dir / "foreign.json"
        trigger_foreign_source.write_text("{}\n", encoding="utf-8")
        trigger_foreign_archive = trigger_foreign_dir / "foreign-archive.json"
        trigger_foreign_archive.write_text("{}\n", encoding="utf-8")
        _, task_tfr, state_tfr, record_tfr, job_tfr = run_case(
            "foreign-trigger",
            "success",
            task_patch={"repo": "other"},
            extra_repo="other",
            from_queue=False,
            trigger_source=trigger_foreign_source,
            trigger_archive=trigger_foreign_archive,
        )
        entry_tfr = state_tfr["tasks"][task_tfr["id"]]
        assert entry_tfr["status"] == "done", (
            f"foreign trigger task failed: {entry_tfr}"
        )
        context_tfr = (job_tfr / "p0-context.md").read_text(encoding="utf-8")
        for rel, text in selftest_docs.items():
            assert text in context_tfr, (
                f"foreign trigger context missing {rel}"
            )
        assert [d["path"] for d in entry_tfr.get("context_docs", [])] == list(
            P0_MANDATORY_DOCS
        )
        assert record_count(record_tfr) == 1

        # Trigger file single-consumption and idempotent atomic cleanup.
        trigger_task = dict(goal_task_base)
        trigger_task["id"] = "goal-trigger-selftest"
        trigger_dir = work / "trigger-goals"
        trigger_dir.mkdir(parents=True, exist_ok=True)
        trigger_path = trigger_dir / "task.json"
        trigger_path.write_text(json.dumps(trigger_task), encoding="utf-8")
        claimed = claim_trigger_file(trigger_dir)
        assert claimed is not None
        claimed_task, claimed_job, claimed_source, claimed_archive = claimed
        assert claimed_task["id"] == trigger_task["id"]
        assert not claimed_source.exists(), "claimed trigger remained in watch dir"
        assert claimed_archive.is_file() and claimed_archive.parent == claimed_job
        assert claimed_job in claimed_job.parents or claimed_job.is_dir()
        assert claim_trigger_file(trigger_dir) is None, "trigger claimed twice"
        cleanup_consumed_trigger(trigger_dir, claimed_source, claimed_archive)
        cleanup_consumed_trigger(trigger_dir, claimed_source, claimed_archive)
        assert not claimed_source.exists()
        # A fresh trigger reusing the claimed filename during the run is new
        # pending work and must not be deleted by the old run's cleanup.
        fresh_trigger = trigger_dir / "task.json"
        fresh_trigger.write_text(json.dumps(trigger_task) + "\n", encoding="utf-8")
        cleanup_consumed_trigger(trigger_dir, claimed_source, claimed_archive)
        assert fresh_trigger.exists(), "cleanup deleted a fresh trigger with same filename"
        fresh_trigger.unlink()
        unrelated = trigger_dir / "operator-note.txt"
        unrelated.write_text("keep me\n", encoding="utf-8")
        cleanup_consumed_trigger(trigger_dir, claimed_source, claimed_archive)
        assert unrelated.exists(), "cleanup removed an unclaimed file"

        # Atomic queue file rewrite preserves kept entries, mode and leaves no
        # partial/temp files behind.
        atomic_queue = work / "atomic-queue.json"
        atomic_queue.write_text(
            json.dumps({"tasks": [{"id": "keep-me"}, {"id": "remove-me"}]}) + "\n",
            encoding="utf-8",
        )
        atomic_queue.chmod(0o640)
        assert remove_queue_task_from_file(atomic_queue, "remove-me") is True, (
            "atomic queue rewrite did not remove requested task"
        )
        assert json.loads(atomic_queue.read_text(encoding="utf-8")) == {
            "tasks": [{"id": "keep-me"}]
        }, "atomic queue rewrite changed kept entries"
        assert (atomic_queue.stat().st_mode & 0o777) == 0o640, (
            "atomic queue rewrite changed file mode"
        )
        assert not list(work.glob(f".{atomic_queue.name}.*.tmp")), (
            "atomic queue rewrite left temp files behind"
        )

        # During PSK rotation grace, remote fetch/ls-remote/verify must fall
        # back to the previous PSK when the active credential is rejected.
        psk_cfg = GitConfig(
            endpoint="https://env.invalid",
            psk="active-psk",
            previous_psk="previous-psk",
            psk_file=work / "psk-active",
            previous_psk_file=work / "psk-previous",
        )
        psk_cfg.psk_file.write_text("active-psk\n", encoding="utf-8")
        psk_cfg.previous_psk_file.write_text("previous-psk\n", encoding="utf-8")
        original_run_git = run_git
        remote_calls: list[tuple[str, Path]] = []

        def fake_auth_run_git(args, *, cwd, cfg, askpass, psk_file):
            remote_calls.append((args[0], psk_file))
            if psk_file == psk_cfg.psk_file and args[0] in {"fetch", "ls-remote"}:
                return subprocess.CompletedProcess(["git", *args], 128, "", "auth rejected")
            if args[0] == "ls-remote":
                return subprocess.CompletedProcess(
                    ["git", *args], 0, "abc123\trefs/heads/main\n", ""
                )
            if args[0] == "rev-parse":
                return subprocess.CompletedProcess(["git", *args], 0, "abc123\n", "")
            if args[0] == "merge-base":
                return subprocess.CompletedProcess(["git", *args], 0, "", "")
            return subprocess.CompletedProcess(["git", *args], 0, "", "")

        globals()["run_git"] = fake_auth_run_git
        try:
            verify_remote_branch_contains(
                work, "main", "abc123", psk_cfg, work / "askpass"
            )
            head_after_rebase = rebase_onto_remote(
                work, "main", psk_cfg, work / "askpass"
            )
        finally:
            globals()["run_git"] = original_run_git
        assert head_after_rebase == "abc123"
        assert any(
            cmd == "fetch" and path == psk_cfg.previous_psk_file
            for cmd, path in remote_calls
        ), f"verify/rebase did not fall back to previous PSK: {remote_calls}"
        assert any(
            cmd == "ls-remote" and path == psk_cfg.previous_psk_file
            for cmd, path in remote_calls
        ), f"ls-remote did not fall back to previous PSK: {remote_calls}"

        # EBADF on the long-lived RPC event log reopens append-only and keeps
        # earlier lines instead of aborting the worker attempt.
        event_log = work / "rpc-events.jsonl"
        event_handle = event_log.open("w", encoding="utf-8")
        event_handle.write("first-line\n")
        event_handle.flush()
        os.close(event_handle.fileno())
        event_handle = write_rpc_event_line(
            event_handle, event_log, "second-line"
        )
        event_handle.close()
        assert event_log.read_text(encoding="utf-8").splitlines() == [
            "first-line",
            "second-line",
        ], "EBADF event-log recovery lost or corrupted lines"

        # Trigger through run_task on a rejected goal: failure still leaves no
        # consumed trigger in the watched directory.
        bare_tg, _root_tg = make_goal_repo("trigger-failure", [keep_task])
        trigger_dir2 = work / "trigger-goals-failure"
        trigger_dir2.mkdir(parents=True, exist_ok=True)
        bad_task = dict(goal_task_base)
        bad_task["id"] = "goal-trigger-bad"
        bad_task["task"] = " "
        (trigger_dir2 / "bad.json").write_text(json.dumps(bad_task), encoding="utf-8")
        os.environ["FAKE_PI_MODE"] = "success"
        record_tg = work / "record-trigger-failure.jsonl"
        os.environ["FAKE_PI_RECORD"] = str(record_tg)
        claimed_bad = claim_trigger_file(trigger_dir2)
        assert claimed_bad is not None
        bad_task2, bad_job, bad_source, bad_archive = claimed_bad
        state_tg: dict = {"tasks": {}}
        run_task(
            bad_task2,
            state_tg,
            job_dir=bad_job,
            from_queue=False,
            trigger_source=bad_source,
            trigger_archive=bad_archive,
            goals_dir=trigger_dir2,
        )
        assert not bad_source.exists(), "failed trigger remained in watch dir"
        assert not list(trigger_dir2.iterdir()), "watch dir should have no consumed trigger"
        assert record_count(record_tg) == 0
        assert state_tg["tasks"][bad_task2["id"]]["status"] == "failed"

        # BLOCKED trigger: accepted blocker commit is pushed, task is failed,
        # and the consumed trigger is gone from the watch directory.
        bare_bl, _root_bl = make_goal_repo("trigger-blocked", [keep_task])
        trigger_dir3 = work / "trigger-goals-blocked"
        trigger_dir3.mkdir(parents=True, exist_ok=True)
        blocked_task = dict(goal_task_base)
        blocked_task["id"] = "goal-trigger-blocked"
        (trigger_dir3 / "blocked.json").write_text(json.dumps(blocked_task), encoding="utf-8")
        os.environ["FAKE_PI_MODE"] = "blocked"
        record_bl = work / "record-trigger-blocked.jsonl"
        os.environ["FAKE_PI_RECORD"] = str(record_bl)
        claimed_bl = claim_trigger_file(trigger_dir3)
        assert claimed_bl is not None
        blocked_task2, blocked_job, blocked_source, blocked_archive = claimed_bl
        state_bl: dict = {"tasks": {}}
        run_task(
            blocked_task2,
            state_bl,
            job_dir=blocked_job,
            from_queue=False,
            trigger_source=blocked_source,
            trigger_archive=blocked_archive,
            goals_dir=trigger_dir3,
        )
        entry_bl = state_bl["tasks"][blocked_task2["id"]]
        assert entry_bl["status"] == "blocked" and entry_bl.get("blocked") is True
        assert not blocked_source.exists(), "BLOCKED trigger remained in watch dir"
        assert not list(trigger_dir3.iterdir())
        assert record_count(record_bl) == 1

        # Explicit trigger retry of a still-queued task: on GOAL DONE the
        # matching queue entry must be consumed instead of left behind as
        # stale done work in the queue.
        queued_retry_task = dict(goal_task_base)
        queued_retry_task["id"] = "goal-trigger-queued-retry"
        bare_tq, _root_tq = make_goal_repo(
            "trigger-queued-retry", [queued_retry_task, keep_task]
        )
        trigger_dir4 = work / "trigger-goals-queued-retry"
        trigger_dir4.mkdir(parents=True, exist_ok=True)
        (trigger_dir4 / "queued-retry.json").write_text(
            json.dumps(queued_retry_task), encoding="utf-8"
        )
        os.environ["FAKE_PI_MODE"] = "success"
        record_tq = work / "record-trigger-queued-retry.jsonl"
        os.environ["FAKE_PI_RECORD"] = str(record_tq)
        claimed_tq = claim_trigger_file(trigger_dir4)
        assert claimed_tq is not None
        tq_task, tq_job, tq_source, tq_archive = claimed_tq
        state_tq: dict = {"tasks": {}}
        run_task(
            tq_task,
            state_tq,
            job_dir=tq_job,
            from_queue=False,
            trigger_source=tq_source,
            trigger_archive=tq_archive,
            goals_dir=trigger_dir4,
        )
        assert state_tq["tasks"][tq_task["id"]]["status"] == "done", state_tq
        assert [t["id"] for t in json.loads(
            read_bare_text(bare_tq, "agent-queue/queue.json")
        )["tasks"]] == [keep_task["id"]], (
            "trigger retry of a queued task left the consumed queue entry behind"
        )
        assert not list(trigger_dir4.iterdir())
        assert record_count(record_tq) == 1

        # BLOCKED queue task: blocker commit is pushed, but the queue entry is
        # retained (not consumed) and not auto-retried as if it succeeded.
        bare_bq, task_bq, state_bq, record_bq, _job_bq = run_case(
            "blocked-queue", "blocked"
        )
        entry_bq = state_bq["tasks"][task_bq["id"]]
        assert entry_bq["status"] == "blocked" and entry_bq.get("blocked") is True
        assert task_retry_allowed(task_bq, entry_bq) is False, (
            "blocked task must stay queued for operator retry, not auto-loop"
        )
        assert [t["id"] for t in json.loads(
            read_bare_text(bare_bq, "agent-queue/queue.json")
        )["tasks"]] == [task_bq["id"], keep_task["id"]], (
            "BLOCKED queue task was consumed instead of retained"
        )
        assert record_count(record_bq) == 1
        assert "queue_retained=true" in (work / "job-blocked-queue" / "worker.log").read_text(encoding="utf-8")

        # Every queue phase selected deepseek-flash and the default ladder used
        # deepseek-flash only; reject any legacy pro model setting.
        phase_entries = [
            json.loads(line)
            for line in phase_record.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        phases_seen = {entry["phase"] for entry in phase_entries}
        assert {"translate", "postcheck", "validate"} <= phases_seen, (
            f"selftest did not record all one-shot phases: {sorted(phases_seen)}"
        )
        for entry in phase_entries:
            argv = entry["argv"]
            assert argv[argv.index("--provider") + 1] == "deepseek", argv
            model_arg = argv[argv.index("--model") + 1]
            assert model_arg == "deepseek-flash", (
                f"phase {entry['phase']} ran non-flash model {model_arg!r}"
            )
        rpc_entries = [
            json.loads(line)
            for line in record_ok.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert rpc_entries, "no segment RPC record for model check"
        for entry in rpc_entries:
            argv = entry["argv"]
            assert argv[argv.index("--provider") + 1] == "deepseek", argv
            assert argv[argv.index("--model") + 1] == "deepseek-flash", argv
        recorded = json.dumps(phase_entries) + record_ok.read_text(encoding="utf-8")
        assert "deepseek-v4-pro" not in recorded and "deepseek-pro" not in recorded
        # The default ladder and worker environment are the adaptive ones.
        assert parse_thinking_ladder(None) == [
            "off", "off", "off", "low", "low", "high", "max"
        ]
        assert env().get("PYTHONPYCACHEPREFIX") == "/dev/shm"
        assert not thread_errors, f"unhandled worker thread errors: {thread_errors}"

        print(
            "agent-queue self-test passed: mock queue, old/new PSK grace, "
            "local bare git, unreachable retry/no-pause, GitHub fallback, mandatory P0 doc context "
            "snapshot with missing-doc fail-closed, canonical P000-P999 band parsing/ordering, "
            "main/preprod/testing push-policy boundaries (P099/P100/P199/P200), "
            "P100-P199 preprod/task-branch route, P200-P999 testing-branch route, "
            "short priority forms rejected, cross-band event metadata/dedup/failure isolation, "
            "testing-branch/VM precheck, adaptive off→low→max ladder with retries, "
            "goal RPC segment dispatch, high python parse self-check, deterministic Nix "
            "parse/format/host-unit check and same-level repair, adaptive post-check/"
            "validation evidence gates, multi-segment queue-grab integration, verified push, missing-push, "
            "remote-mismatch, timeout, trivial-goal rejection, single-consumption, "
            "queue-entry retention until post-check/validation and atomic cleanup, "
            "consume-failure cooldown state retention, malformed-queue retry, failed/blocked-trigger retry, "
            "deepseek-flash-only model policy, adaptive default ladder and PYTHONPYCACHEPREFIX hygiene, "
            "foreign-repo mandatory doc fallback, bounded git timeout and chunked RPC fd cleanup, "
            "acceptance_commands and run-all-tests.sh fail-closed gates, P100 always-validated "
            "with executed-check evidence, wildcard repo-* public discovery/index/LLM selection "
            "with private/unrelated exclusion, isolated per-repo branches/commits and atomic "
            "all-repos-success consumption, empty/unknown/private selection rejection and "
            "partial-failure queue retention"
        )
        return 0
    except Exception as exc:
        tb = traceback.extract_tb(exc.__traceback__)
        where = ""
        if tb:
            where = f" at {Path(tb[-1].filename).name}:{tb[-1].lineno}"
        reason = sanitize_reason(str(exc)) or type(exc).__name__
        print(
            f"agent-queue self-test FAILED{where}: {reason}",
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
        saved_mirror = saved_git_env.get("AGENT_QUEUE_MIRROR_ROOT")
        if saved_mirror is None:
            os.environ.pop("AGENT_QUEUE_MIRROR_ROOT", None)
        else:
            os.environ["AGENT_QUEUE_MIRROR_ROOT"] = saved_mirror
        globals()["MODEL"] = saved_model
        threading.excepthook = original_thread_hook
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
            cfg = load_git_config()
            if cfg.github:
                tasks = read_queue(cfg=cfg)
            else:
                client = InternalGitClient(cfg, timeout=args.timeout)
                tasks = read_queue(client, cfg=cfg)
        except InternalGitError as exc:
            print(
                f"queue endpoint check blocked: {sanitize_reason(str(exc))}",
                file=sys.stderr,
            )
            return 2
        except Exception as exc:
            print(
                f"queue endpoint check blocked: {sanitize_reason(str(exc))}",
                file=sys.stderr,
            )
            return 2
        backend = "github" if cfg.github else "internal"
        print(f"queue endpoint check ok ({backend}): queue tasks={len(tasks)}")
        return 0

    STATE_DIR.mkdir(parents=True, exist_ok=True)
    GOALS_DIR.mkdir(parents=True, exist_ok=True)
    with LOCK_FILE.open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("agent-queue: another instance is already running", file=sys.stderr)
            return 1
        write_current_pid()
        atexit.register(clear_current_pid)
        state = load_state()
        # A crash leaves no worker process; do not silently claim a running task.
        for tid, entry in state.get("tasks", {}).items():
            if entry.get("status") == "running":
                entry["status"] = "failed"
                entry["error"] = "interrupted by worker restart"
                entry["finished_at"] = now()
        save_state(state)
        print(
            f"[{now()}] agent-queue started internal-repo={REPO}/{QUEUE_PATH}@{BRANCH} "
            f"task_workers={TASK_WORKERS} segment_workers={SEGMENT_WORKERS} "
            f"thinking_ladder={','.join(THINKING_LADDER)}",
            flush=True,
        )
        ensure_segment_workers()
        task_pool = concurrent.futures.ThreadPoolExecutor(
            max_workers=TASK_WORKERS, thread_name_prefix="agent-task"
        )
        futures: dict[concurrent.futures.Future, str] = {}
        last_poll = 0.0

        def launch_task(task: dict, **kwargs) -> None:
            tid = str(task["id"])
            with ACTIVE_LOCK:
                ACTIVE_TASKS.add(tid)

            def runner() -> None:
                try:
                    run_task(task, state, **kwargs)
                finally:
                    with ACTIVE_LOCK:
                        ACTIVE_TASKS.discard(tid)

            futures[task_pool.submit(runner)] = tid

        while True:
            for fut in list(futures):
                if not fut.done():
                    continue
                tid = futures.pop(fut)
                try:
                    fut.result()
                except Exception as exc:
                    print(
                        f"[{now()}] task worker {tid} crashed: {sanitize_reason(str(exc))}",
                        file=sys.stderr,
                        flush=True,
                    )
            if PAUSE_FILE.exists():
                time.sleep(5)
                continue
            while len(futures) < TASK_WORKERS:
                claimed = claim_trigger_file()
                if claimed is None:
                    break
                trigger_task, trigger_job_dir, source, archive = claimed
                tid = str(trigger_task["id"])
                with ACTIVE_LOCK:
                    active = tid in ACTIVE_TASKS
                with STATE_LOCK:
                    entry = state["tasks"].get(tid)
                if not trigger_task_should_launch(trigger_task, entry, active):
                    cleanup_consumed_trigger(GOALS_DIR, source, archive)
                    continue
                launch_task(
                    trigger_task,
                    job_dir=trigger_job_dir,
                    from_queue=False,
                    trigger_source=source,
                    trigger_archive=archive,
                    goals_dir=GOALS_DIR,
                )
            if len(futures) >= TASK_WORKERS:
                time.sleep(1)
                continue
            current = time.monotonic()
            if futures and current - last_poll < POLL_SECONDS:
                time.sleep(1)
                continue
            tasks = poll_queue(state)
            last_poll = time.monotonic()
            if tasks is None:
                time.sleep(1 if futures else POLL_SECONDS)
                continue
            with ACTIVE_LOCK:
                active_tasks = set(ACTIVE_TASKS)
            with STATE_LOCK:
                state_snapshot = {
                    tid: dict(entry)
                    for tid, entry in state.get("tasks", {}).items()
                    if isinstance(entry, dict)
                }
            for task in order_queue_tasks(tasks):
                if len(futures) >= TASK_WORKERS:
                    break
                if not task_is_valid(task):
                    continue
                tid = str(task["id"])
                if tid in active_tasks:
                    continue
                entry = state_snapshot.get(tid)
                if not task_retry_allowed(task, entry):
                    continue
                launch_task(task)
                active_tasks.add(tid)
            time.sleep(1 if futures else POLL_SECONDS)


if __name__ == "__main__":
    raise SystemExit(main())
