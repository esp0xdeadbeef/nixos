#!/usr/bin/env python3
"""Periodic verifier/watchdog for the P0 agent-queue cleanup contract.

Reviews the worker implementation, runs its hermetic self-test, then drives the
real worker code against temporary local bare repositories and watched trigger
directories for done, blocked, and failed outcomes. It also checks the live
queue/state/trigger paths for consumed tasks that remain active. Any failure
writes an audit record with sanitized evidence and sends exactly one redacted
operator alert through secret-alert-mail; a verified fix writes a pass record
and sends no email. The live queue file is read-only to this verifier.
"""

from __future__ import annotations

import argparse
import ast
import contextlib
import email
import fcntl
import hashlib
import importlib.util
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_REPO = os.environ.get(
    "P0_CLEANUP_VERIFIER_REPO", "/persist/home/deadbeef/github/nixos"
)
DEFAULT_QUEUE_REPO = os.environ.get(
    "P0_CLEANUP_VERIFIER_QUEUE_REPO", DEFAULT_REPO
)
DEFAULT_STATE_DIR = Path(
    os.environ.get("AGENT_QUEUE_STATE_DIR", "/persist/agent-queue")
)
DEFAULT_GOALS_DIR = Path(
    os.environ.get("AGENT_QUEUE_GOALS_DIR", str(DEFAULT_STATE_DIR / "goals"))
)
DEFAULT_AUDIT_FILE = os.environ.get(
    "P0_CLEANUP_VERIFIER_AUDIT",
    str(DEFAULT_STATE_DIR / "p0-cleanup-verifier.jsonl"),
)
DEFAULT_ALERT_CMD = os.environ.get(
    "P0_CLEANUP_VERIFIER_ALERT_CMD", "secret-alert-mail"
)
DEFAULT_REMEDIATION_STATE = os.environ.get(
    "P0_CLEANUP_VERIFIER_REMEDIATION_STATE",
    str(DEFAULT_STATE_DIR / "p0-cleanup-verifier-remediation.json"),
)
DEFAULT_QUARANTINE_DIR = os.environ.get(
    "P0_CLEANUP_VERIFIER_QUARANTINE_DIR",
    str(DEFAULT_STATE_DIR / "p0-cleanup-quarantine"),
)
DEFAULT_REPAIR_CMD = os.environ.get(
    "P0_CLEANUP_VERIFIER_REPAIR_CMD", "s-agents-p0-cleanup-verifier-repair"
)
DEFAULT_LOCK_FILE = os.environ.get(
    "P0_CLEANUP_VERIFIER_LOCK_FILE", str(DEFAULT_STATE_DIR / ".lock")
)
# Loop/depth guards for the remediation fixer agent. A finding keyed in this
# set was produced by a fixer dispatch and must never recursively dispatch.
FIXER_FINDING_PREFIX = "fixer-remediation-"
MAX_FIXER_DEPTH = int(os.environ.get("P0_CLEANUP_VERIFIER_MAX_FIXER_DEPTH", "1"))
REM_DEDUP_WINDOW_SECONDS = int(
    os.environ.get("P0_CLEANUP_VERIFIER_REMEDIATION_DEDUP_SECONDS", "3600")
)
FIX_TASK_ID = "p0-rpc-goal-runner"
GOALS_LOCK_NAME = "agent-queue-goals.lock"
AGENT_QUEUE_REL = Path(
    "nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py"
)
QUEUE_REL = Path("agent-queue/queue.json")
URL_RE = re.compile(r"\b[A-Za-z][A-Za-z0-9+.-]*://[^\s'\"<>]+")
QUERY_RE = re.compile(r"\?[^\s'\"<>]+")
CREDENTIAL_RE = re.compile(
    r"(?i)\b(psk|token|password|passwd|secret|api[_-]?key)\s*[:=]\s*\S+"
)
TERMINAL_STATUSES = {"done", "failed", "blocked", "completed"}
STALE_QUEUE_STATUSES = {"done", "completed"}
# The worker selftest can take several minutes while the queue is saturated
# with parallel pi agents; keep it below the systemd unit timeout but generous.
WORKER_SELFTEST_TIMEOUT_SECONDS = int(
    os.environ.get("AGENT_QUEUE_WORKER_SELFTEST_TIMEOUT_SECONDS", "600")
)


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def sanitize(text: object, limit: int = 1500) -> str:
    cleaned = URL_RE.sub("<url>", str(text))
    cleaned = QUERY_RE.sub("", cleaned)
    cleaned = CREDENTIAL_RE.sub(r"\1=<redacted>", cleaned)
    return " ".join(cleaned.split())[:limit]


def append_audit(path: Path, record: dict) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(record, sort_keys=True) + "\n")
    except OSError as exc:
        print(f"p0-cleanup-verifier: audit write failed: {sanitize(exc)}", file=sys.stderr)


def load_json(path: Path, default: object) -> object:
    if not path.is_file():
        return default
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return default


def read_jsonl(path: Path) -> list[dict]:
    if not path.is_file():
        return []
    records: list[dict] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        try:
            item = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(item, dict):
            records.append(item)
    return records


def call_name(node: ast.Call) -> str | None:
    if isinstance(node.func, ast.Name):
        return node.func.id
    if isinstance(node.func, ast.Attribute):
        return node.func.attr
    return None


def calls_in(node: ast.AST) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    for child in ast.walk(node):
        if isinstance(child, ast.Call):
            name = call_name(child)
            if name:
                found.append((getattr(child, "lineno", 0), name))
    return found


def call_attr_bases(node: ast.AST) -> set[str]:
    bases: set[str] = set()
    for child in ast.walk(node):
        if isinstance(child, ast.Call) and isinstance(child.func, ast.Attribute):
            base = child.func.value
            if isinstance(base, ast.Name):
                bases.add(base.id)
    return bases


def static_review(source_text: str) -> list[str]:
    findings: list[str] = []
    try:
        tree = ast.parse(source_text)
    except SyntaxError as exc:
        return [f"review: agent-queue.py is not valid Python: {exc}"]
    functions = {
        node.name: node for node in tree.body if isinstance(node, ast.FunctionDef)
    }
    required = [
        "run_task",
        "consume_queue_entry",
        "remove_queue_task_from_file",
        "claim_trigger_file",
        "cleanup_consumed_trigger",
        "write_goal_file",
        "write_p0_context",
        "run_goal_rpc",
    ]
    missing = [name for name in required if name not in functions]
    if missing:
        findings.append(
            "review: missing required cleanup/RPC functions: " + ", ".join(missing)
        )

    def reachable(start: str, targets: set[str]) -> dict[str, int]:
        """Line numbers of the first call path from start to each target."""
        found: dict[str, int] = {}
        seen: set[str] = set()
        frontier = [start]
        while frontier:
            fn_name = frontier.pop()
            fn = functions.get(fn_name)
            if fn is None or fn_name in seen:
                continue
            seen.add(fn_name)
            for line, name in calls_in(fn):
                if name in targets:
                    found.setdefault(name, line)
                if name in functions and name not in seen:
                    frontier.append(name)
                # Segment workers launch goals off a queue: follow the worker
                # loop and its execute_segment call so the queued path counts.
                if (
                    (name == "put" and "SEGMENT_QUEUE" in call_attr_bases(fn))
                    or name == "segment_worker_loop"
                ) and "execute_segment" in functions:
                    found.setdefault("execute_segment", line)
                    if "segment_worker_loop" in functions and "segment_worker_loop" not in seen:
                        frontier.append("segment_worker_loop")
        return found

    run_task = functions.get("run_task")
    if run_task is not None:
        calls = calls_in(run_task)
        # run_task only dispatches: the queue/goal lifecycle lives in its
        # per-repo worker (run_task_in_repo today, run_task itself on older
        # revisions, run_wildcard_task for glob repos). Resolve the delegation
        # chain so the review follows the worker code instead of demanding
        # calls in a dispatcher that no longer makes them.
        chain: list[ast.FunctionDef] = [run_task]
        seen_chain: set[str] = {"run_task"}
        frontier = [run_task]
        while frontier:
            current = frontier.pop()
            for _, name in calls_in(current):
                target = functions.get(name)
                if (
                    target is not None
                    and name not in seen_chain
                    and (name == "run_task" or name.startswith("run_task_"))
                ):
                    seen_chain.add(name)
                    chain.append(target)
                    frontier.append(target)
        lines: dict[str, int] = {}
        for fn in chain:
            for line, name in calls_in(fn):
                lines.setdefault(name, line)
        # The worker launches goals through a segment worker (run_segments ->
        # execute_segment -> run_goal_rpc) or, on older revisions, directly via
        # run_goal_rpc. Resolve either path transitively.
        launch_lines = reachable("run_task", {"run_goal_rpc", "execute_segment"})
        if "run_goal_rpc" not in launch_lines and "execute_segment" not in launch_lines:
            findings.append("review: run_task does not call run_goal_rpc")
        # Ordering must be compared at the launch call site inside the
        # resolved worker chain, not at a transitive callee's line elsewhere
        # in the file.
        chain_calls = [(line, name) for fn in chain for line, name in calls_in(fn)]
        direct_launch = [
            line
            for line, name in chain_calls
            if name in {"run_goal_rpc", "run_segments", "translate_task_segments", "execute_segment"}
        ]
        launch_line = min(direct_launch) if direct_launch else None
        test_lines = [
            line
            for line, name in chain_calls
            if name in {"run_post_check", "run_preprod_validation"}
        ]
        if "consume_queue_entry" not in lines:
            findings.append("review: run_task does not call consume_queue_entry")
        if "write_p0_context" not in lines:
            findings.append(
                "review: run_task does not load the mandatory P0 doc context"
            )
        consume_line = lines.get("consume_queue_entry")
        if consume_line is not None and launch_line is not None and consume_line <= launch_line:
            findings.append(
                "review: run_task consumes queue entry before launching the goal"
            )
        if consume_line is not None and any(consume_line <= line for line in test_lines):
            findings.append(
                "review: run_task consumes queue entry before post-check/validation"
            )
        if (
            "write_p0_context" in lines
            and launch_line is not None
            and lines["write_p0_context"] > launch_line
        ):
            findings.append(
                "review: run_task renders P0 doc context after launching the goal"
            )
        finally_cleanup = False
        for fn in chain:
            for node in ast.walk(fn):
                if isinstance(node, ast.Try):
                    for stmt in node.finalbody:
                        if any(name == "cleanup_consumed_trigger" for _, name in calls_in(stmt)):
                            finally_cleanup = True
        if not finally_cleanup:
            findings.append(
                "review: run_task finally block does not call cleanup_consumed_trigger"
            )

    consume = functions.get("consume_queue_entry")
    if consume is not None:
        names = {name for _, name in calls_in(consume)}
        if "remove_queue_task_from_file" not in names:
            findings.append(
                "review: consume_queue_entry does not delete the consumed queue entry"
            )
        if "push_branch" not in names:
            findings.append("review: consume_queue_entry does not push the deletion")

    remove_fn = functions.get("remove_queue_task_from_file")
    if remove_fn is not None:
        names = {name for _, name in calls_in(remove_fn)}
        if "replace" not in names and "rename" not in names:
            findings.append(
                "review: remove_queue_task_from_file is not an atomic file replacement"
            )

    cleanup_fn = functions.get("cleanup_consumed_trigger")
    if cleanup_fn is not None:
        names = {name for _, name in calls_in(cleanup_fn)}
        if "unlink" not in names:
            findings.append(
                "review: cleanup_consumed_trigger does not delete the watched trigger"
            )
    return findings


def worker_selftest_source(
    repo: Path | None, pinned: Path
) -> Path:
    """Prefer the checkout repo-watch advances over the store-pinned copy.

    The deployed store copy freezes at the last s-agents build while the
    checkout keeps moving with main, so selftesting the pinned copy masks
    regressions in the new worker until the next deploy. Use the live repo
    worker when present and fall back to the pinned copy otherwise.
    """
    if repo is not None:
        live = repo / AGENT_QUEUE_REL
        if live.is_file():
            return live
    return pinned


def run_worker_selftest(
    source_path: Path, timeout: int = WORKER_SELFTEST_TIMEOUT_SECONDS
) -> tuple[bool, str]:
    env = os.environ.copy()
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    try:
        proc = subprocess.run(
            [sys.executable, str(source_path), "--selftest"],
            text=True,
            capture_output=True,
            env=env,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return False, f"worker selftest timed out after {timeout}s"
    output = (proc.stdout or "") + (proc.stderr or "")
    lowered = output.lower()
    if proc.returncode != 0:
        tail = " | ".join(output.strip().splitlines()[-4:])
        return False, f"worker selftest failed (exit {proc.returncode}): {sanitize(tail)}"
    if "self-test passed" not in lowered:
        return False, "worker selftest exited 0 without a pass marker"
    if "single-consumption" not in lowered or "cleanup" not in lowered:
        return False, "worker selftest did not report single-consumption/cleanup coverage"
    return True, "worker selftest passed"


FAKE_PI = """#!/usr/bin/env python3
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path

record_path = os.environ.get("FAKE_PI_RECORD")
mode = os.environ.get("FAKE_PI_MODE", "success")


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\\n")
    sys.stdout.flush()


if "--print" in sys.argv:
    phase = os.environ.get("AGENT_QUEUE_PHASE", "unknown")
    if phase == "translate":
        out = {"summary": "1 segment", "segments": [{
            "id": "s1",
            "instruction": "Implement segment 1 of the parent task.",
            "acceptance": "Commit the segment change and show verification output.",
            "depends_on": [],
        }]}
    elif phase == "postcheck":
        out = {"ok": True, "issues": [], "needs_validation": False,
               "validation_hint": "run the acceptance checks"}
    elif phase == "validate":
        out = {"ok": True, "evidence": "probe validation passed", "commands": ["true"]}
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
if record_path:
    with open(record_path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({
            "argv": sys.argv,
            "cwd": os.getcwd(),
            "message": message,
            "files": [str(path) for path in goal_files],
            "mode": mode,
        }) + "\\n")

Path("solution.txt" if mode == "success" else "blocker.txt").write_text(
    "work\\n", encoding="utf-8"
)
subprocess.run(["git", "add", "-A"], check=True)
subject = "solution: verifier probe" if mode == "success" else "BLOCKED: verifier probe"
subprocess.run(["git", "commit", "-q", "-m", subject, "-m",
                "tried: probe\\noutput: refused\\ncannot: probe"], check=True)
commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
spec_hash = hashlib.sha256()
for path in goal_files:
    spec_hash.update(path.read_text(encoding="utf-8").encode("utf-8"))
spec = spec_hash.hexdigest()
emit({"id": cmd.get("id"), "type": "response", "command": "prompt",
      "success": True, "data": {"disposition": "started"}})
emit({"type": "agent_start"})
if mode == "success":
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
"""


@contextlib.contextmanager
def isolated_git_env(work: Path):
    keys = [
        "GIT_AUTHOR_NAME",
        "GIT_AUTHOR_EMAIL",
        "GIT_COMMITTER_NAME",
        "GIT_COMMITTER_EMAIL",
        "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_SYSTEM",
        "FAKE_PI_MODE",
        "FAKE_PI_RECORD",
    ]
    saved = {key: os.environ.get(key) for key in keys}
    try:
        os.environ["GIT_AUTHOR_NAME"] = "p0-cleanup-verifier"
        os.environ["GIT_AUTHOR_EMAIL"] = "verifier@selftest.localhost"
        os.environ["GIT_COMMITTER_NAME"] = "p0-cleanup-verifier"
        os.environ["GIT_COMMITTER_EMAIL"] = "verifier@selftest.localhost"
        os.environ["GIT_CONFIG_GLOBAL"] = "/dev/null"
        os.environ["GIT_CONFIG_SYSTEM"] = "/dev/null"
        yield
    finally:
        for key, value in saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def git_proc(args: list[str], *, cwd: Path | None = None, check: bool = True) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_SYSTEM"] = "/dev/null"
    proc = subprocess.run(
        ["git", *args],
        cwd=str(cwd) if cwd else None,
        env=env,
        text=True,
        capture_output=True,
    )
    if check and proc.returncode != 0:
        raise RuntimeError(
            f"git {' '.join(args)} failed: {sanitize((proc.stderr or proc.stdout).strip())}"
        )
    return proc


def load_worker_module(source_path: Path):
    name = f"agent_queue_verifier_probe_{os.getpid()}_{id(source_path)}"
    spec = importlib.util.spec_from_file_location(name, source_path)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not create import spec for agent-queue.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    try:
        spec.loader.exec_module(module)
    except Exception:
        sys.modules.pop(name, None)
        raise
    return name, module


def make_bare_repo(
    work: Path,
    name: str,
    tasks: list[dict],
    docs: tuple[str, ...] | list[str],
) -> tuple[Path, Path]:
    remotes = work / f"remotes-{name}"
    bare = remotes / "owner" / "nixos.git"
    bare.parent.mkdir(parents=True, exist_ok=True)
    git_proc(["init", "--bare", "-q", "-b", "main", str(bare)])
    seed = work / f"seed-{name}"
    git_proc(["clone", "-q", str(bare), str(seed)])
    queue_path = seed / QUEUE_REL
    queue_path.parent.mkdir(parents=True, exist_ok=True)
    queue_path.write_text(json.dumps({"tasks": tasks}, indent=2) + "\n", encoding="utf-8")
    (seed / "README.md").write_text("seed\n", encoding="utf-8")
    for rel in docs:
        doc_path = seed / rel
        doc_path.parent.mkdir(parents=True, exist_ok=True)
        doc_path.write_text(
            f"# verifier fixture {rel}\nFIXTURE-DOC::{rel}\n", encoding="utf-8"
        )
    git_proc(["add", "-A"], cwd=seed)
    git_proc(["commit", "-q", "-m", "seed"], cwd=seed)
    git_proc(["branch", "-M", "main"], cwd=seed)
    git_proc(["push", "-q", "-u", "origin", "main"], cwd=seed)
    git_proc(["symbolic-ref", "HEAD", "refs/heads/main"], cwd=bare)
    return bare, remotes


def remote_queue(bare: Path) -> object:
    proc = git_proc(["--git-dir", str(bare), "show", "main:agent-queue/queue.json"])
    return json.loads(proc.stdout)


def record_count(path: Path) -> int:
    if not path.is_file():
        return 0
    return len([line for line in path.read_text(encoding="utf-8").splitlines() if line.strip()])


def run_behavior_probes(source_path: Path) -> tuple[list[str], list[str]]:
    findings: list[str] = []
    evidence: list[str] = []
    work = Path(tempfile.mkdtemp(prefix="p0-cleanup-verifier-probes-"))
    module_name = ""
    try:
        with isolated_git_env(work):
            fake_pi = work / "fake-pi.py"
            fake_pi.write_text(FAKE_PI, encoding="utf-8")
            fake_pi.chmod(0o755)
            module_name, mod = load_worker_module(source_path)
            state_dir = work / "state"
            state_dir.mkdir(parents=True, exist_ok=True)
            endpoint = work / "endpoint"
            psk = work / "psk"
            previous_psk = work / "previous-psk"
            psk.write_text("verifier-probe-psk\n", encoding="utf-8")
            previous_psk.write_text("verifier-probe-previous-psk\n", encoding="utf-8")
            mod.STATE_DIR = state_dir
            mod.PAUSE_FILE = state_dir / "PAUSE"
            mod.STATE_FILE = state_dir / "state.json"
            mod.CURRENT_PID_FILE = state_dir / "current.pid"
            mod.LOCK_FILE = state_dir / ".lock"
            mod.REPO = "owner/nixos"
            mod.QUEUE_PATH = str(QUEUE_REL)
            mod.BRANCH = "main"
            mod.GIT_URL_FILE = endpoint
            mod.GIT_PSK_FILE = psk
            mod.GIT_PREVIOUS_PSK_FILE = previous_psk
            mod.ENDPOINT_TIMEOUT_SECONDS = 5.0
            mod.PI = str(fake_pi)
            mod.TIMEOUT_SECONDS = 30.0

            keep_task = {
                "id": "operator-keep-task",
                "repo": "nixos",
                "priority": "P000",
                "subagents": False,
                "task": "Operator-owned task that must remain verbatim.",
                "acceptance": "Do not rewrite this entry.",
            }
            base_task = {
                "id": "probe-task",
                "repo": "nixos",
                "priority": "P000",
                "subagents": False,
                "task": "Implement deterministic cleanup in the probe repository.",
                "acceptance": "Run the probe checks and push to main.",
            }

            def case(
                name: str,
                mode: str,
                *,
                from_queue: bool,
                task_patch: dict | None = None,
                expected: str,
                second_run: bool = False,
            ) -> None:
                task = dict(base_task)
                task["id"] = f"probe-{name}"
                if task_patch:
                    task.update(task_patch)
                tasks = [task, keep_task] if from_queue else [keep_task]
                bare, remotes = make_bare_repo(
                    work, name, tasks, mod.P0_MANDATORY_DOCS
                )
                endpoint.write_text(remotes.as_uri() + "\n", encoding="utf-8")
                goals_dir = work / f"goals-{name}"
                goals_dir.mkdir(parents=True, exist_ok=True)
                mod.GOALS_DIR = goals_dir
                record = work / f"record-{name}.jsonl"
                os.environ["FAKE_PI_MODE"] = mode
                os.environ["FAKE_PI_RECORD"] = str(record)
                state: dict = {"tasks": {}}
                job_dir = work / f"job-{name}"
                if from_queue:
                    mod.run_task(
                        task,
                        state,
                        job_dir=job_dir,
                        from_queue=True,
                        goals_dir=goals_dir,
                    )
                else:
                    trigger = goals_dir / f"{name}.json"
                    trigger.write_text(json.dumps(task), encoding="utf-8")
                    claimed = mod.claim_trigger_file(goals_dir)
                    assert claimed is not None, f"{name}: trigger was not claimed"
                    claimed_task, claimed_job, source, archive = claimed
                    assert not source.exists(), f"{name}: claimed trigger stayed in watch dir"
                    assert archive.is_file(), f"{name}: trigger was not archived in job dir"
                    assert claimed_job.is_dir(), f"{name}: trigger job dir was not created"
                    mod.run_task(
                        claimed_task,
                        state,
                        job_dir=claimed_job,
                        from_queue=False,
                        trigger_source=source,
                        trigger_archive=archive,
                        goals_dir=goals_dir,
                    )
                entry = state["tasks"][task["id"]]
                if expected == "done":
                    assert entry["status"] == "done", f"{name}: expected done, got {entry}"
                elif expected == "blocked":
                    assert entry["status"] == "blocked" and entry.get("blocked") is True, (
                        f"{name}: expected retained blocked task, got {entry}"
                    )
                elif expected == "push-failed":
                    assert entry["status"] == "failed" and "mandatory git push" in entry.get("error", ""), (
                        f"{name}: expected mandatory push failure, got {entry}"
                    )
                elif expected == "rejected":
                    assert entry["status"] == "failed" and "goal rejected" in entry.get("error", ""), (
                        f"{name}: expected goal rejection, got {entry}"
                    )

                if from_queue:
                    remote = remote_queue(bare)
                    remote_tasks = remote.get("tasks", []) if isinstance(remote, dict) else remote
                    ids = [t.get("id") for t in remote_tasks if isinstance(t, dict)]
                    if expected == "done":
                        assert ids == [keep_task["id"]], (
                            f"{name}: consumed queue entry remained or other entries changed: ids={ids}"
                        )
                        assert remote_tasks == [keep_task], (
                            f"{name}: kept operator queue entry was modified"
                        )
                        assert task["id"] not in json.dumps(remote), (
                            f"{name}: terminal-marked consumed task remained in queue"
                        )
                        if second_run:
                            before = record_count(record)
                            mod.run_task(
                                task,
                                {"tasks": {}},
                                job_dir=work / f"job-{name}-again",
                                from_queue=True,
                                goals_dir=goals_dir,
                            )
                            assert record_count(record) == before, (
                                f"{name}: consumed queue task launched pi a second time"
                            )
                    else:
                        assert ids == [task["id"], keep_task["id"]], (
                            f"{name}: failed/blocked/unverified queue task must stay queued: ids={ids}"
                        )
                        assert remote_tasks == [task, keep_task], (
                            f"{name}: retained queue entries were modified"
                        )
                else:
                    assert not source.exists(), f"{name}: consumed trigger remained in watch dir"
                    assert not list(goals_dir.iterdir()), (
                        f"{name}: watched trigger directory still has files"
                    )
                    assert mod.claim_trigger_file(goals_dir) is None, (
                        f"{name}: consumed trigger could be claimed again"
                    )

            case("done-queue", "success", from_queue=True, expected="done", second_run=True)
            evidence.append("probe done-queue: PASS (queue entry deleted, kept entry intact, no relaunch)")
            case("blocked-queue", "blocked", from_queue=True, expected="blocked")
            evidence.append("probe blocked-queue: PASS (queue entry retained on BLOCKED)")
            case(
                "failed-queue",
                "success",
                from_queue=True,
                task_patch={"push": False},
                expected="push-failed",
            )
            evidence.append("probe failed-queue: PASS (queue entry retained for retry on unverified push failure)")
            case("done-trigger", "success", from_queue=False, expected="done")
            evidence.append("probe done-trigger: PASS (watched trigger deleted, archived in job dir)")
            case("blocked-trigger", "blocked", from_queue=False, expected="blocked")
            evidence.append("probe blocked-trigger: PASS (watched trigger deleted on BLOCKED)")
            case(
                "failed-trigger",
                "success",
                from_queue=False,
                task_patch={"task": " ", "acceptance": " "},
                expected="rejected",
            )
            evidence.append("probe failed-trigger: PASS (watched trigger deleted on rejection)")
    except Exception as exc:
        findings.append(f"behavior probe failed: {sanitize(exc)}")
    finally:
        if module_name:
            sys.modules.pop(module_name, None)
        shutil.rmtree(work, ignore_errors=True)
    return findings, evidence


def authoritative_queue_data(
    repo: Path, queue_path: Path
) -> tuple[object, str, bool]:
    """Return (queue_data, source_label, local_checkout_behind).

    The worker consumes queue entries on the remote branch, not in the
    persistent checkout. A dirty checkout can lag origin/main even though the
    task was already consumed remotely; inspect the origin ref when the local
    HEAD is a strict ancestor so stale local files cannot trigger a false
    cleanup/repair loop, and so remediation never edits a lagging mirror.
    """
    queue_data = load_json(queue_path, None)
    queue_source = str(queue_path)
    head_proc = git_proc(["rev-parse", "--verify", "HEAD"], cwd=repo, check=False)
    origin_proc = git_proc(
        ["rev-parse", "--verify", "refs/remotes/origin/main"], cwd=repo, check=False
    )
    if (
        head_proc.returncode == 0
        and origin_proc.returncode == 0
        and head_proc.stdout.strip() != origin_proc.stdout.strip()
        and git_proc(
            ["merge-base", "--is-ancestor", "HEAD", "refs/remotes/origin/main"],
            cwd=repo,
            check=False,
        ).returncode
        == 0
    ):
        remote_proc = git_proc(
            ["show", f"refs/remotes/origin/main:{QUEUE_REL}"], cwd=repo, check=False
        )
        if remote_proc.returncode == 0:
            try:
                return (
                    json.loads(remote_proc.stdout),
                    f"origin/main:{QUEUE_REL} (local checkout behind)",
                    True,
                )
            except json.JSONDecodeError:
                pass
    return queue_data, queue_source, False


def check_live_state(
    repo: Path,
    state_file: Path,
    goals_dir: Path,
    jobs_dir: Path,
    queue_repo: Path | None = None,
) -> tuple[list[str], list[str]]:
    findings: list[str] = []
    evidence: list[str] = []
    queue_repo = Path(queue_repo) if queue_repo is not None else repo
    queue_path = queue_repo / QUEUE_REL
    queue_data, queue_source, _behind = authoritative_queue_data(queue_repo, queue_path)
    state_data = load_json(state_file, {})
    state_tasks = (
        state_data.get("tasks", {}) if isinstance(state_data, dict) else {}
    )
    if not isinstance(state_tasks, dict):
        state_tasks = {}

    queue_tasks: list[dict] = []
    if queue_data is None:
        if queue_path.is_file():
            findings.append(f"live queue file is not valid JSON: {queue_path}")
        queue_tasks = []
    elif isinstance(queue_data, dict):
        raw_tasks = queue_data.get("tasks", [])
        if not isinstance(raw_tasks, list):
            findings.append("live queue tasks field is not a list")
        else:
            queue_tasks = [t for t in raw_tasks if isinstance(t, dict)]
    elif isinstance(queue_data, list):
        queue_tasks = [t for t in queue_data if isinstance(t, dict)]
    else:
        findings.append("live queue file must be an object or list")

    for task in queue_tasks:
        task_id = str(task.get("id") or "")
        if not task_id:
            continue
        entry = state_tasks.get(task_id)
        status = entry.get("status") if isinstance(entry, dict) else None
        if status in STALE_QUEUE_STATUSES:
            findings.append(
                f"stale consumed task remains active in {QUEUE_REL}: "
                f"task={task_id} state_status={status}"
            )
        task_status = task.get("status")
        if isinstance(task_status, str) and task_status.lower() in TERMINAL_STATUSES:
            findings.append(
                f"queue entry is terminal-marked instead of deleted: "
                f"task={task_id} queue_status={task_status}"
            )

    goals_count = 0
    if goals_dir.is_dir():
        for entry_path in sorted(goals_dir.iterdir()):
            if entry_path.name.startswith(".") or not entry_path.is_file():
                continue
            goals_count += 1
            try:
                obj = json.loads(entry_path.read_text(encoding="utf-8"))
            except (json.JSONDecodeError, OSError):
                continue
            candidate = obj
            if isinstance(obj, dict) and isinstance(obj.get("task"), dict) and "id" not in obj:
                candidate = obj["task"]
            if not isinstance(candidate, dict):
                continue
            task_id = str(candidate.get("id") or "")
            if not task_id:
                continue
            state_entry = state_tasks.get(task_id)
            status = state_entry.get("status") if isinstance(state_entry, dict) else None
            # Only consumed tasks are stale triggers. Failed tasks are retried
            # and blocked tasks are retained for operator retry, so a new
            # trigger for either is legitimate pending work, not a leftover.
            if status in STALE_QUEUE_STATUSES:
                findings.append(
                    f"consumed goal/trigger file remains in watched directory: "
                    f"file={entry_path.name} task={task_id} state_status={status}"
                )

    jobs_count = 0
    if jobs_dir.is_dir():
        jobs_count = sum(1 for _ in jobs_dir.iterdir())
    evidence.append(
        f"live check: queue_source={queue_source} queue_tasks={len(queue_tasks)} "
        f"state_tasks={len(state_tasks)} watched_goal_files={goals_count} "
        f"jobs={jobs_count}"
    )
    return findings, evidence


def verify(
    repo: Path,
    *,
    state_file: Path,
    goals_dir: Path,
    jobs_dir: Path,
    queue_repo: Path | None = None,
) -> dict:
    findings: list[str] = []
    evidence: list[str] = []
    repo = repo.resolve()
    source_path = repo / AGENT_QUEUE_REL
    head = git_proc(["rev-parse", "HEAD"], cwd=repo, check=False).stdout.strip()
    source_sha = None
    if not source_path.is_file():
        findings.append(f"review: worker implementation missing: {source_path}")
    else:
        source_text = source_path.read_text(encoding="utf-8")
        source_sha = hashlib.sha256(source_text.encode("utf-8")).hexdigest()
        evidence.append(f"implementation: {AGENT_QUEUE_REL} sha256={source_sha[:16]}")
        findings.extend(static_review(source_text))
        ok, note = run_worker_selftest(source_path)
        if ok:
            evidence.append(f"worker selftest: PASS ({note})")
        else:
            findings.append(note)
        probe_findings, probe_evidence = run_behavior_probes(source_path)
        findings.extend(probe_findings)
        evidence.extend(probe_evidence)

    queue_repo = Path(queue_repo) if queue_repo is not None else repo
    live_findings, live_evidence = check_live_state(
        repo, state_file, goals_dir, jobs_dir, queue_repo=queue_repo
    )
    findings.extend(live_findings)
    evidence.extend(live_evidence)
    return {
        "passed": not findings,
        "findings": findings,
        "evidence": evidence,
        "repo": str(repo),
        "repo_head": head or None,
        "source_sha256": source_sha,
    }


def build_alert_body(result: dict, audit_file: Path) -> tuple[str, str]:
    findings = result.get("findings", [])
    subject = f"[s-agents][P000 queue cleanup verifier failure] {FIX_TASK_ID}"
    lines = [
        "The P0 queue-cleanup verifier on s-agents detected a failure.",
        "",
        f"time: {now()}",
        f"task_id: {FIX_TASK_ID}",
        "priority: P000",
        "repo: nixos",
        f"target_commit: {result.get('repo_head') or 'unknown'}",
        f"implementation_sha256: {result.get('source_sha256') or 'missing'}",
        f"findings: {len(findings)}",
        "",
    ]
    for i, finding in enumerate(findings, 1):
        lines.append(f"{i}. {sanitize(finding)}")
    lines.extend(
        [
            "",
            f"Full audit record: {audit_file}",
            "No secret values or private URLs are included in this alert.",
        ]
    )
    return subject, "\n".join(lines)


def send_failure_alert(
    result: dict, audit_file: Path, alert_cmd: str
) -> tuple[bool, str]:
    subject, body = build_alert_body(result, audit_file)
    summary = "; ".join(sanitize(f, 500) for f in result.get("findings", []))
    command = shlex.split(alert_cmd)
    if not command:
        return False, "alert command is empty"
    command.extend(
        [
            "--kind",
            "cleanup-failure",
            "--tool",
            "p0-cleanup-verifier",
            "--target",
            "agent-queue cleanup",
            "--reason",
            summary[:1500],
            "--task-id",
            FIX_TASK_ID,
            "--priority",
            "P000",
            "--repo",
            "nixos",
            "--cwd",
            result.get("repo", ""),
            "--audit-file",
            str(audit_file),
            "--subject",
            subject,
            "--body",
            body,
        ]
    )
    try:
        proc = subprocess.run(command, text=True, capture_output=True, timeout=60)
    except Exception as exc:
        return False, f"alert command failed to run: {sanitize(exc)}"
    if proc.returncode != 0:
        detail = sanitize((proc.stderr or proc.stdout or "").strip())
        return False, f"alert command exited {proc.returncode}: {detail}"
    return True, "operator alert sent"


def run_verification(
    repo: Path,
    *,
    state_file: Path,
    goals_dir: Path,
    jobs_dir: Path,
    audit_file: Path,
    alert_cmd: str,
    remediation_state_file: Path | None = None,
    quarantine_dir: Path | None = None,
    lock_file: Path | None = None,
    repair_cmd: str = DEFAULT_REPAIR_CMD,
    queue_repo: Path | None = None,
) -> int:
    queue_repo = Path(queue_repo) if queue_repo is not None else repo
    result = verify(
        repo,
        state_file=state_file,
        goals_dir=goals_dir,
        jobs_dir=jobs_dir,
        queue_repo=queue_repo,
    )
    record = {
        "timestamp": now(),
        "event": "p0_cleanup_verification",
        "status": "pass" if result["passed"] else "fail",
        "task_id": FIX_TASK_ID,
        "repo": result["repo"],
        "repo_head": result["repo_head"],
        "source_sha256": result["source_sha256"],
        "checks": [sanitize(item, 1000) for item in result["evidence"]],
        "findings": [sanitize(item, 1500) for item in result["findings"]],
    }
    append_audit(audit_file, record)
    if result["passed"]:
        print(
            f"p0-cleanup-verifier PASS: {len(result['evidence'])} checks "
            f"for {result['repo']}@{str(result['repo_head'] or 'unknown')[:12]}"
        )
        return 0

    print(
        f"p0-cleanup-verifier FAIL: {len(result['findings'])} finding(s); "
        "operator alert requested",
        file=sys.stderr,
    )
    for finding in result["findings"]:
        print(f"  - {sanitize(finding)}", file=sys.stderr)
    # Stale queue/trigger findings get the bounded remediation path: one
    # deduplicated redacted alert, deterministic cleanup under the worker lock,
    # bounded fixer dispatch if unsafe/failed, and a follow-up alert. Other
    # (implementation/selftest) failures keep the plain operator alert.
    stale_prefixes = (
        "stale consumed task remains active",
        "queue entry is terminal-marked instead of deleted",
        "consumed goal/trigger file remains in watched directory",
    )
    stale_findings = [
        f for f in result["findings"] if f.startswith(stale_prefixes)
    ]
    if stale_findings:
        remediation = remediate_stale_state(
            repo,
            queue_repo=queue_repo,
            state_file=state_file,
            goals_dir=goals_dir,
            audit_file=audit_file,
            alert_cmd=alert_cmd,
            remediation_state_file=(
                remediation_state_file
                or Path(DEFAULT_REMEDIATION_STATE)
            ),
            quarantine_dir=quarantine_dir or Path(DEFAULT_QUARANTINE_DIR),
            lock_file=lock_file or (state_file.parent / ".lock"),
            repair_cmd=repair_cmd,
        )
        print(
            "p0-cleanup-verifier: stale-state remediation "
            f"result={remediation['result']} "
            f"pruned={len(remediation['pruned'])} "
            f"quarantined={len(remediation['quarantined'])}"
        )
        # The remediation path already sent its own alerts; the plain failure
        # alert below is only for non-stale (implementation) findings.
        non_stale = [
            f for f in result["findings"] if f not in stale_findings
        ]
        if not non_stale:
            return 1
        result = dict(result)
        result["findings"] = non_stale
    alert_ok, alert_note = send_failure_alert(result, audit_file, alert_cmd)
    if not alert_ok:
        append_audit(
            audit_file,
            {
                "timestamp": now(),
                "event": "p0_cleanup_verifier_alert",
                "status": "failed",
                "task_id": FIX_TASK_ID,
                "error": sanitize(alert_note, 500),
            },
        )
        print(f"p0-cleanup-verifier: {sanitize(alert_note)}", file=sys.stderr)
    else:
        print("p0-cleanup-verifier: one redacted operator alert sent")
    return 1


# ---------------------------------------------------------------------------
# Stale-state remediation (detect -> alert -> deterministic cleanup ->
# bounded fixer dispatch -> follow-up). Every mutation is gated by the
# worker's own `.lock`; an actively running worker fails the attempt closed.
# ---------------------------------------------------------------------------

def load_remediation_state(path: Path) -> dict:
    data = load_json(path, None)
    if not isinstance(data, dict):
        return {}
    return data


def save_remediation_state(path: Path, state: dict) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
        tmp.write_text(
            json.dumps(state, indent=2, sort_keys=True) + "\n", encoding="utf-8"
        )
        tmp.replace(path)
    except OSError as exc:
        print(
            f"p0-cleanup-verifier: remediation state write failed: {sanitize(exc)}",
            file=sys.stderr,
        )


@contextlib.contextmanager
def worker_lock(lock_file: Path):
    """Yield True while holding the worker's exclusive lock, else False.

    Uses the same lock file and flock protocol as agent-queue.py. A non-blocking
    acquire means a live worker always wins and mutation fails closed; when
    acquired, the lock is held for the whole read-modify-replace cleanup so a
    worker cannot start midway through the mutation.
    """
    handle = None
    acquired = False
    try:
        try:
            lock_file.parent.mkdir(parents=True, exist_ok=True)
            handle = lock_file.open("a+")
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            acquired = True
        except (BlockingIOError, OSError):
            acquired = False
        yield acquired
    finally:
        if handle is not None:
            if acquired:
                with contextlib.suppress(OSError):
                    fcntl.flock(handle, fcntl.LOCK_UN)
            with contextlib.suppress(OSError):
                handle.close()


def worker_lock_held(lock_file: Path) -> bool:
    """True when a live agent-queue worker holds the queue lock."""
    with worker_lock(lock_file) as acquired:
        return not acquired


def read_queue_file(queue_path: Path) -> tuple[list[dict], dict | None]:
    data = load_json(queue_path, None)
    if data is None:
        return [], None
    if isinstance(data, dict):
        raw_tasks = data.get("tasks", [])
        if not isinstance(raw_tasks, list):
            return [], data
        return [t for t in raw_tasks if isinstance(t, dict)], data
    if isinstance(data, list):
        return [t for t in data if isinstance(t, dict)], None
    return [], None


def classify_stale(
    queue_tasks: list[dict], state_tasks: dict
) -> tuple[list[dict], list[dict], list[str]]:
    """Partition queue entries into prunable, ambiguous-terminal and notes.

    Only entries whose state ledger says terminal-consumed (`done`/`completed`)
    are prunable. A queue entry itself marked terminal without that ledger
    confirmation is ambiguous: keep it verbatim and escalate for review. Valid
    pending, running, retry-cooldown (`failed`), blocked and operator-owned
    entries are kept untouched.
    """
    prunable: list[dict] = []
    ambiguous_terminal: list[dict] = []
    notes: list[str] = []
    for task in queue_tasks:
        task_id = str(task.get("id") or "")
        if not task_id:
            notes.append("skipped queue entry without id")
            continue
        entry = state_tasks.get(task_id)
        status = entry.get("status") if isinstance(entry, dict) else None
        if status in STALE_QUEUE_STATUSES:
            prunable.append(task)
            continue
        task_status = task.get("status")
        if (
            isinstance(task_status, str)
            and task_status.lower() in TERMINAL_STATUSES
        ):
            ambiguous_terminal.append(task)
            notes.append(
                f"terminal-marked queue entry without terminal ledger state: {task_id}"
            )
    return prunable, ambiguous_terminal, notes


def prune_queue_entries(queue_path: Path, ids: set[str]) -> bool:
    """Remove only the given ids, preserving every other entry verbatim."""
    data = load_json(queue_path, None)
    if data is None:
        return False
    if isinstance(data, dict):
        raw_tasks = data.get("tasks")
        if not isinstance(raw_tasks, list):
            return False
        tasks = raw_tasks
        wrapper = data
    elif isinstance(data, list):
        tasks = data
        wrapper = None
    else:
        return False
    kept = [
        task
        for task in tasks
        if not (isinstance(task, dict) and str(task.get("id") or "") in ids)
    ]
    if len(kept) == len(tasks):
        return False
    if wrapper is None:
        out = kept
    else:
        wrapper["tasks"] = kept
        out = wrapper
    fd, tmp_name = tempfile.mkstemp(
        prefix=f".{queue_path.name}.", suffix=".tmp", dir=str(queue_path.parent)
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(out, indent=2) + "\n")
            handle.flush()
            os.fsync(handle.fileno())
        with contextlib.suppress(OSError):
            os.chmod(tmp_name, queue_path.stat().st_mode & 0o777)
        os.replace(tmp_name, queue_path)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(tmp_name)
        raise
    return True


def find_stale_triggers(goals_dir: Path, state_tasks: dict) -> list[tuple[Path, str, str]]:
    """Return (path, task_id, state_status) for consumed triggers only."""
    stale: list[tuple[Path, str, str]] = []
    if not goals_dir.is_dir():
        return stale
    for entry_path in sorted(goals_dir.iterdir()):
        if entry_path.name.startswith(".") or not entry_path.is_file():
            continue
        try:
            obj = json.loads(entry_path.read_text(encoding="utf-8"))
        except (json.JSONDecodeError, OSError):
            continue
        candidate = obj
        if isinstance(obj, dict) and isinstance(obj.get("task"), dict) and "id" not in obj:
            candidate = obj["task"]
        if not isinstance(candidate, dict):
            continue
        task_id = str(candidate.get("id") or "")
        if not task_id:
            continue
        state_entry = state_tasks.get(task_id)
        status = state_entry.get("status") if isinstance(state_entry, dict) else None
        if status in STALE_QUEUE_STATUSES:
            stale.append((entry_path, task_id, status))
    return stale


def quarantine_trigger(entry_path: Path, quarantine_dir: Path) -> Path | None:
    """Archive (never delete) a stale trigger under the quarantine dir."""
    try:
        quarantine_dir.mkdir(parents=True, exist_ok=True)
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        dest = quarantine_dir / f"{stamp}-{entry_path.name}"
        suffix = 2
        while dest.exists():
            dest = quarantine_dir / f"{stamp}-{suffix}-{entry_path.name}"
            suffix += 1
        shutil.move(str(entry_path), str(dest))
        return dest
    except OSError:
        return None


# ---- fixer eligibility, dedup and bounded dispatch ----


def fixer_finding_ids(findings: list[str]) -> bool:
    """True if the findings were produced by a fixer (loop guard)."""
    return any(FIXER_FINDING_PREFIX in finding for finding in findings)


def update_dedup(
    state: dict,
    finding_key: str,
    finding_ids: list[str],
    event: str,
    status: str,
    stamp: str,
) -> None:
    bucket = state.setdefault("alert_dedup", {})
    bucket[f"{finding_key}:{event}"] = {"at": stamp, "status": status}
    for finding_id in finding_ids:
        bucket[f"{finding_id}:{event}"] = {"at": stamp, "status": status}
    state["fingerprint"] = finding_key


def dedup_alert(
    state: dict, finding_key: str, finding_ids: list[str], event: str, stamp: str
) -> bool:
    """Return True only when this alert event was already successfully sent.

    Failed or crashed-pending sends are retried rather than suppressed.
    """
    bucket = state.setdefault("alert_dedup", {})
    key = f"{finding_key}:{event}"
    for prior_key, meta in list(bucket.items()):
        if not isinstance(meta, dict):
            bucket.pop(prior_key, None)
            continue
        if prior_key == key:
            if meta.get("status") != "sent":
                bucket.pop(prior_key, None)
                continue
            try:
                prior_ts = datetime.fromisoformat(meta.get("at", "")).timestamp()
            except (TypeError, ValueError):
                prior_ts = 0.0
            now_ts = datetime.fromisoformat(stamp).timestamp()
            if now_ts - prior_ts <= REM_DEDUP_WINDOW_SECONDS:
                return True
            bucket.pop(prior_key, None)
    bucket[key] = {"at": stamp, "status": "pending"}
    for finding_id in finding_ids:
        bucket[f"{finding_id}:{event}"] = {"at": stamp, "status": "pending"}
    return False


def send_remediation_alert(
    *,
    alert_cmd: str,
    audit_file: Path,
    kind: str,
    subject: str,
    body: str,
    reason: str,
) -> bool:
    command = shlex.split(alert_cmd)
    if not command:
        return False
    command.extend(
        [
            "--kind",
            kind,
            "--tool",
            "p0-cleanup-verifier",
            "--target",
            "agent-queue stale-state remediation",
            "--reason",
            sanitize(reason, 1000),
            "--task-id",
            FIX_TASK_ID,
            "--priority",
            "P000",
            "--repo",
            "nixos",
            "--audit-file",
            str(audit_file),
            "--subject",
            subject,
            "--body",
            body,
        ]
    )
    try:
        proc = subprocess.run(command, text=True, capture_output=True, timeout=60)
    except Exception as exc:
        print(
            f"p0-cleanup-verifier: remediation alert failed to run: {sanitize(exc)}",
            file=sys.stderr,
        )
        return False
    if proc.returncode != 0:
        print(
            "p0-cleanup-verifier: remediation alert exited "
            f"{proc.returncode}: {sanitize((proc.stderr or proc.stdout or '').strip())}",
            file=sys.stderr,
        )
        return False
    return True


def dispatch_fixer_agent(
    *,
    repair_cmd: str,
    state: dict,
    finding_key: str,
    finding_ids: list[str],
    stale_context: str,
) -> tuple[bool, str]:
    """Dispatch one bounded remediation/fixer via the repair trigger primitive.

    Defaults to invoking the existing `s-agents-p0-cleanup-verifier-repair`
    helper, which writes a single P000 trigger into the goals dir (the
    agent-queue then runs a bounded task). The trigger is explicitly scoped to
    the stale-state context via `P0_CLEANUP_FIXER_CONTEXT` env so the fixer
    cannot recurse onto fixer-created findings; the repair helper's own dedup
    guard prevents duplicate triggers.
    """
    if fixer_finding_ids([stale_context]):
        return False, "refusing to dispatch on fixer-created finding"
    depth = int(state.get("fixer_depth", 0))
    if depth >= MAX_FIXER_DEPTH:
        return False, f"fixer dispatch depth {depth} reached max {MAX_FIXER_DEPTH}"
    command = shlex.split(repair_cmd)
    if not command:
        return False, "repair command is empty"
    branch = state.setdefault("fixer_dispatch", {})
    if finding_key in branch:
        return False, "fixer already dispatched for this finding"
    env = os.environ.copy()
    env["P0_CLEANUP_FIXER_CONTEXT"] = sanitize(stale_context, 1500)
    env["P0_CLEANUP_FIXER_FINDING_KEY"] = finding_key
    try:
        proc = subprocess.run(
            command,
            text=True,
            capture_output=True,
            timeout=120,
            env=env,
        )
    except Exception as exc:
        branch[finding_key] = {
            "at": now(),
            "status": "failed",
            "error": sanitize(exc),
        }
        state["fixer_depth"] = depth + 1
        return False, f"fixer command failed to run: {sanitize(exc)}"
    if proc.returncode != 0:
        detail = sanitize((proc.stderr or proc.stdout or "").strip())
        branch[finding_key] = {
            "at": now(),
            "status": "failed",
            "error": detail,
        }
        state["fixer_depth"] = depth + 1
        return False, f"fixer command exited {proc.returncode}: {detail}"
    branch[finding_key] = {"at": now(), "status": "dispatched"}
    state["fixer_depth"] = depth + 1
    return True, "bounded fixer dispatch requested"


def remediate_stale_state(
    repo: Path,
    *,
    state_file: Path,
    goals_dir: Path,
    audit_file: Path,
    alert_cmd: str,
    remediation_state_file: Path,
    quarantine_dir: Path,
    lock_file: Path,
    repair_cmd: str,
    queue_repo: Path | None = None,
) -> dict:
    """Detect + remediate stale queue/trigger state best-effort and bounded.

    Order: (1) safe detection under the worker lock, (2) deduplicated redacted
    alert about what will be attempted, (3) deterministic cleanup under the
    same lock (prune only terminal-consumed entries, quarantine stale
    triggers), (4) bounded fixer dispatch when cleanup is unsafe/failed,
    (5) follow-up alert and audit record for every action.
    """
    stamp = now()
    rem_state = load_remediation_state(remediation_state_file)
    queue_repo = Path(queue_repo) if queue_repo is not None else repo
    queue_path = queue_repo / QUEUE_REL
    with worker_lock(lock_file) as probe_acquired:
        lock_is_held = not probe_acquired
        state_tasks = {}
        state_data = load_json(state_file, {})
        if isinstance(state_data, dict) and isinstance(state_data.get("tasks"), dict):
            state_tasks = state_data["tasks"]
        queue_data, queue_source, checkout_behind = authoritative_queue_data(
            repo, queue_path
        )
        if not checkout_behind:
            queue_tasks, _wrapper = read_queue_file(queue_path)
        elif isinstance(queue_data, dict):
            queue_tasks = [
                t for t in queue_data.get("tasks", []) if isinstance(t, dict)
            ]
        elif isinstance(queue_data, list):
            queue_tasks = [t for t in queue_data if isinstance(t, dict)]
        else:
            queue_tasks = []
        prunable, ambiguous_terminal, notes = classify_stale(
            queue_tasks, state_tasks
        )
        stale_triggers = find_stale_triggers(goals_dir, state_tasks)

    # Finding identifiers = prunable/ambiguous queue task ids + stale triggers.
    finding_ids = sorted(
        {str(t.get("id")) for t in prunable + ambiguous_terminal if t.get("id")}
        | {path.name for path, _tid, _s in stale_triggers}
    )
    finding_key = hashlib.sha256(
        ("|".join(finding_ids) or "clean").encode("utf-8")
    ).hexdigest()[:32]
    # Fixer depth bounds one remediation chain. A distinct finding starts a
    # new chain, otherwise a single past escalation would permanently disable
    # fixer dispatch for all future stale-state incidents.
    previous_fingerprint = rem_state.get("fingerprint")
    if previous_fingerprint and previous_fingerprint != finding_key:
        rem_state["fixer_depth"] = 0

    if not finding_ids:
        append_audit(
            audit_file,
            {
                "timestamp": stamp,
                "event": "p0_cleanup_remediation",
                "status": "clean",
                "finding_key": finding_key,
                "notes": [sanitize(n) for n in notes],
            },
        )
        return {
            "result": "clean",
            "finding_key": finding_key,
            "pruned": [],
            "quarantined": [],
            "fixer": None,
        }

    # (1) Detection ran under the lock probe; mutation reacquires the lock and
    # holds it across the whole cleanup below (a worker always wins).

    # (2) Immediate deduplicated redacted operator alert.
    initial_sent = False
    initial_dup = dedup_alert(rem_state, finding_key, finding_ids, "initial", stamp)
    if not initial_dup:
        findings_text = [
            f"stale consumed task remains active in {QUEUE_REL}: "
            f"task={str(t.get('id'))} state_status="
            f"{(state_tasks.get(str(t.get('id'))) or {}).get('status')}"
            for t in prunable
        ] + [
            f"queue entry is terminal-marked instead of deleted: "
            f"task={str(t.get('id'))} queue_status={t.get('status')} state_status="
            f"{(state_tasks.get(str(t.get('id'))) or {}).get('status')}"
            for t in ambiguous_terminal
        ] + [
            f"consumed goal/trigger file remains in watched directory: "
            f"file={path.name} task={tid} state_status={_s}"
            for path, tid, _s in stale_triggers
        ]
        subject = (
            f"[s-agents][P000 stale queue remediation] {finding_key[:12]}"
        )
        lines = [
            "P0 queue cleanup verifier detected stale queue/trigger state.",
            "",
            f"time: {stamp}",
            f"finding_key: {finding_key}",
            f"stale entries: {len(finding_ids)}",
            f"worker lock held: {'yes' if lock_is_held else 'no'}",
            "",
            "findings:",
        ]
        for item in findings_text:
            lines.append(f"- {sanitize(item)}")
        lines += [
            "",
            (
                "planned remediation: prune terminal-consumed queue entries, "
                "quarantine stale triggers, preserve all other entries verbatim, "
                "bounded fixer dispatch if unsafe/failed"
            ),
            "No secret values, addresses or private URLs are included in this alert.",
        ]
        body = "\n".join(lines)
        initial_sent = send_remediation_alert(
            alert_cmd=alert_cmd,
            audit_file=audit_file,
            kind="cleanup-stale-notice",
            subject=subject,
            body=body,
            reason=f"stale state detected: {len(finding_ids)} entry/entries",
        )
        update_dedup(
            rem_state,
            finding_key,
            finding_ids,
            "initial",
            "sent" if initial_sent else "failed",
            stamp,
        )
        save_remediation_state(remediation_state_file, rem_state)
        append_audit(
            audit_file,
            {
                "timestamp": stamp,
                "event": "p0_cleanup_remediation_alert",
                "stage": "initial",
                "status": "sent" if initial_sent else "failed",
                "finding_key": finding_key,
                "finding_ids": [sanitize(i) for i in finding_ids],
                "lock_held": lock_is_held,
            },
        )

    # (3) Deterministic cleanup held under the worker lock; fail closed if
    # the lock is held when mutation starts.
    pruned_ids: list[str] = []
    quarantined: list[str] = []
    cleanup_status = "skipped"
    with worker_lock(lock_file) as cleanup_acquired:
        if not cleanup_acquired:
            cleanup_status = "refused-lock-held"
            append_audit(
                audit_file,
                {
                    "timestamp": stamp,
                    "event": "p0_cleanup_remediation_cleanup",
                    "status": "refused",
                    "reason": "worker lock held; refusing to mutate active queue",
                    "finding_key": finding_key,
                },
            )
        else:
            # Revalidate under the same exclusive lock as the mutation so a
            # worker/task state change during the alert phase cannot make us
            # prune an entry that is no longer terminal-consumed.
            fresh_state = load_json(state_file, {})
            fresh_tasks = (
                fresh_state.get("tasks", {})
                if isinstance(fresh_state, dict)
                and isinstance(fresh_state.get("tasks"), dict)
                else {}
            )
            fresh_queue_data, fresh_queue_source, fresh_behind = (
                authoritative_queue_data(queue_repo, queue_path)
            )
            fresh_valid = False
            fresh_queue_tasks: list[dict] = []
            if fresh_behind:
                if isinstance(fresh_queue_data, dict):
                    raw_tasks = fresh_queue_data.get("tasks")
                    if isinstance(raw_tasks, list):
                        fresh_valid = True
                        fresh_queue_tasks = [
                            t for t in raw_tasks if isinstance(t, dict)
                        ]
                elif isinstance(fresh_queue_data, list):
                    fresh_valid = True
                    fresh_queue_tasks = [
                        t for t in fresh_queue_data if isinstance(t, dict)
                    ]
            else:
                fresh_raw = load_json(queue_path, None)
                if isinstance(fresh_raw, dict):
                    raw_tasks = fresh_raw.get("tasks")
                    if isinstance(raw_tasks, list):
                        fresh_valid = True
                        fresh_queue_tasks = [
                            t for t in raw_tasks if isinstance(t, dict)
                        ]
                elif isinstance(fresh_raw, list):
                    fresh_valid = True
                    fresh_queue_tasks = [
                        t for t in fresh_raw if isinstance(t, dict)
                    ]
            if fresh_valid:
                prunable_now, ambiguous_now, _notes_now = classify_stale(
                    fresh_queue_tasks, fresh_tasks
                )
                stale_triggers_now = find_stale_triggers(goals_dir, fresh_tasks)
                cleanup_ok = not ambiguous_now
            else:
                prunable_now, ambiguous_now = [], []
                stale_triggers_now = []
                cleanup_ok = False
                append_audit(
                    audit_file,
                    {
                        "timestamp": stamp,
                        "event": "p0_cleanup_remediation_cleanup",
                        "status": "failed",
                        "reason": (
                            f"refusing to mutate: queue is unreadable or invalid "
                            f"({fresh_queue_source})"
                        ),
                        "finding_key": finding_key,
                    },
                )
            try:
                if not fresh_valid:
                    pass
                elif prunable_now and fresh_behind:
                    # The stale entry is on the consumed branch itself; pruning
                    # the preserved local mirror cannot fix it (and would dirty
                    # the mirror repo-watch refuses to fast-forward). Escalate.
                    cleanup_ok = False
                    append_audit(
                        audit_file,
                        {
                            "timestamp": stamp,
                            "event": "p0_cleanup_remediation_cleanup",
                            "status": "failed",
                            "reason": (
                                f"stale entry present on {fresh_queue_source}; local "
                                "checkout cannot push the removal"
                            ),
                            "finding_key": finding_key,
                        },
                    )
                elif prunable_now:
                    before = {str(t.get("id")) for t in prunable_now if t.get("id")}
                    if prune_queue_entries(queue_path, before):
                        pruned_ids = sorted(before)
                    else:
                        cleanup_ok = False
                for path, _tid, _status in stale_triggers_now:
                    dest = quarantine_trigger(path, quarantine_dir)
                    if dest is not None:
                        quarantined.append(path.name)
                    else:
                        cleanup_ok = False
            except Exception as exc:
                cleanup_ok = False
                append_audit(
                    audit_file,
                    {
                        "timestamp": stamp,
                        "event": "p0_cleanup_remediation_cleanup",
                        "status": "failed",
                        "error": sanitize(exc),
                        "finding_key": finding_key,
                    },
                )
            cleanup_status = "fixed" if cleanup_ok else "failed"
            append_audit(
                audit_file,
                {
                    "timestamp": stamp,
                    "event": "p0_cleanup_remediation_cleanup",
                    "status": cleanup_status,
                    "pruned": pruned_ids,
                    "quarantined": quarantined,
                    "finding_key": finding_key,
                },
            )

    # (4) Bounded fixer dispatch when cleanup was unsafe or failed.
    fixer_status = None
    fixer_note = None
    if cleanup_status in {"refused-lock-held", "failed"}:
        ok, note = dispatch_fixer_agent(
            repair_cmd=repair_cmd,
            state=rem_state,
            finding_key=finding_key,
            finding_ids=finding_ids,
            stale_context=(
                f"stale cleanup {cleanup_status}: "
                + ", ".join(sanitize(i) for i in finding_ids[:20])
            ),
        )
        fixer_status = "dispatched" if ok else "failed"
        fixer_note = note
        save_remediation_state(remediation_state_file, rem_state)
        append_audit(
            audit_file,
            {
                "timestamp": stamp,
                "event": "p0_cleanup_fixer_dispatch",
                "status": fixer_status,
                "finding_key": finding_key,
                "note": sanitize(note),
            },
        )

    # (5) Follow-up alert with remediation result/evidence (fixed/escalated/
    # skipped). Deduplicated per finding so reruns do not spam.
    if cleanup_status == "fixed":
        result_word = "fixed"
    elif fixer_status == "dispatched":
        result_word = "escalated"
    else:
        result_word = "skipped"
    followup_at = now()
    followup_dup = dedup_alert(
        rem_state, finding_key, finding_ids, f"followup:{cleanup_status}", followup_at
    )
    if not followup_dup:
        subject = (
            f"[s-agents][P000 stale queue remediation result] {finding_key[:12]}"
        )
        lines = [
            "P0 queue cleanup verifier remediation follow-up.",
            "",
            f"time: {followup_at}",
            f"finding_key: {finding_key}",
            f"result: {result_word}",
            f"cleanup status: {cleanup_status}",
            f"pruned: {len(pruned_ids)}",
            f"quarantined: {len(quarantined)}",
            f"fixer: {fixer_status or 'not dispatched'}",
            "",
            "evidence:",
        ]
        if pruned_ids:
            lines.append("- pruned queue entries: " + ", ".join(pruned_ids))
        if quarantined:
            lines.append("- quarantined triggers: " + ", ".join(quarantined))
        if fixer_note:
            lines.append(f"- fixer note: {sanitize(fixer_note)}")
        lines.append("No secret values, addresses or private URLs are included in this alert.")
        followup_sent = send_remediation_alert(
            alert_cmd=alert_cmd,
            audit_file=audit_file,
            kind="cleanup-stale-result",
            subject=subject,
            body="\n".join(lines),
            reason=f"remediation {result_word} for {finding_key[:12]}",
        )
        update_dedup(
            rem_state,
            finding_key,
            finding_ids,
            f"followup:{cleanup_status}",
            "sent" if followup_sent else "failed",
            followup_at,
        )
        save_remediation_state(remediation_state_file, rem_state)
        append_audit(
            audit_file,
            {
                "timestamp": followup_at,
                "event": "p0_cleanup_remediation_alert",
                "stage": "followup",
                "status": "sent" if followup_sent else "failed",
                "result": result_word,
                "finding_key": finding_key,
            },
        )
    append_audit(
        audit_file,
        {
            "timestamp": followup_at,
            "event": "p0_cleanup_remediation",
            "status": result_word,
            "finding_key": finding_key,
            "pruned": len(pruned_ids),
            "quarantined": len(quarantined),
            "fixer": fixer_status,
            "live_pass": False,
        },
    )
    return {
        "result": result_word,
        "finding_key": finding_key,
        "pruned": pruned_ids,
        "quarantined": quarantined,
        "fixer": fixer_status,
        "cleanup_status": cleanup_status,
        "lock_held": lock_is_held,
        "initial_alert": initial_sent,
    }


def start_mock_smtp() -> tuple[socket.socket, int, list[dict], threading.Event, threading.Thread]:
    received: list[dict] = []
    stop = threading.Event()
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(5)
    listener.settimeout(0.2)
    port = listener.getsockname()[1]

    def handle(conn: socket.socket) -> None:
        with conn:
            f = conn.makefile("rwb", buffering=0)
            f.write(b"220 cleanup-verifier-selftest ESMTP\r\n")
            data_mode = False
            data_lines: list[bytes] = []
            meta: dict[str, str] = {}
            for raw in f:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                if data_mode:
                    if line == ".":
                        data_mode = False
                        received.append(
                            {
                                "data": b"\n".join(data_lines).decode(
                                    "utf-8", "replace"
                                ),
                                **meta,
                            }
                        )
                        f.write(b"250 OK\r\n")
                    else:
                        data_lines.append(raw.rstrip(b"\r\n"))
                    continue
                upper = line.upper()
                if upper.startswith("EHLO") or upper.startswith("HELO"):
                    f.write(b"250-cleanup-verifier-selftest\r\n250 OK\r\n")
                elif upper.startswith("MAIL FROM"):
                    meta["mail_from"] = line.split(":", 1)[1].strip()
                    f.write(b"250 OK\r\n")
                elif upper.startswith("RCPT TO"):
                    meta["rcpt_to"] = line.split(":", 1)[1].strip()
                    f.write(b"250 OK\r\n")
                elif upper == "DATA":
                    data_mode = True
                    f.write(b"354 End data with <CR><LF>.<CR><LF>\r\n")
                elif upper == "QUIT":
                    f.write(b"221 Bye\r\n")
                    break
                else:
                    f.write(b"250 OK\r\n")

    def serve() -> None:
        while not stop.is_set():
            try:
                conn, _ = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                handle(conn)
            except OSError:
                continue

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    return listener, port, received, stop, thread


def selftest() -> int:
    global prune_queue_entries, send_remediation_alert
    if "AGENT_QUEUE_WORKER_SELFTEST_TIMEOUT_SECONDS" not in os.environ:
        assert WORKER_SELFTEST_TIMEOUT_SECONDS >= 600, (
            "default worker selftest timeout is too short under load: "
            f"{WORKER_SELFTEST_TIMEOUT_SECONDS}s"
        )
    script_dir = Path(__file__).resolve().parent
    pinned_source = Path(
        os.environ.get(
            "P0_CLEANUP_VERIFIER_AGENT_QUEUE_SOURCE",
            str(script_dir / "agent-queue.py"),
        )
    )
    live_repo = Path(
        os.environ.get("P0_CLEANUP_VERIFIER_REPO", str(DEFAULT_REPO))
    )
    source = worker_selftest_source(live_repo, pinned_source)
    # The live repo worker wins when present; assert both the repo-preferred
    # and the store-pinned fallback so a moved checkout cannot silently
    # regress the selftest to the frozen deployed copy.
    probe_work = Path(tempfile.mkdtemp(prefix="p0-cleanup-verifier-source-"))
    try:
        probe_repo = probe_work / "repo"
        probe_live = probe_repo / AGENT_QUEUE_REL
        probe_live.parent.mkdir(parents=True)
        probe_live.write_text("live-worker\n", encoding="utf-8")
        probe_pinned = probe_work / "pinned-agent-queue.py"
        probe_pinned.write_text("pinned-worker\n", encoding="utf-8")
        assert worker_selftest_source(probe_repo, probe_pinned) == probe_live
        assert worker_selftest_source(probe_work / "absent", probe_pinned) == probe_pinned
    finally:
        shutil.rmtree(probe_work, ignore_errors=True)
    alert_source = Path(
        os.environ.get(
            "P0_CLEANUP_VERIFIER_SECRET_ALERT_SOURCE",
            str(script_dir / "secret-alert-mail.py"),
        )
    )
    if not source.is_file():
        print(f"p0-cleanup-verifier selftest FAILED: missing source {source}", file=sys.stderr)
        return 1
    if not alert_source.is_file():
        print(
            f"p0-cleanup-verifier selftest FAILED: missing alert source {alert_source}",
            file=sys.stderr,
        )
        return 1
    work = Path(tempfile.mkdtemp(prefix="p0-cleanup-verifier-selftest-"))
    listener = None
    stop = None
    saved_env: dict[str, str | None] = {}
    env_keys = [
        "SECRET_ALERT_ACCOUNT_ENV",
        "SECRET_ALERT_MAILBOX_ENV",
        "SECRET_ALERT_SMTP_HOST",
        "SECRET_ALERT_SMTP_PORT",
        "SECRET_ALERT_SMTP_SECURITY",
        "SECRET_ALERT_SMTP_URL",
        "SECRET_ALERT_TO",
        "SECRET_ALERT_OPERATOR_EMAIL",
        "SECRET_ALERT_OPERATOR_FILE",
    ]
    try:
        leaked = "https://private.selftest.localhost/path?token=abc"
        assert leaked not in sanitize(leaked)
        assert "://" not in sanitize(leaked)
        assert "token=abc" not in sanitize(leaked)

        listener, port, received, stop, thread = start_mock_smtp()
        account_env = work / "account.env"
        mailbox_env = work / "mailbox.env"
        account_env.write_text(
            "MAIL_ACCOUNT_LOCALPART=alert\n"
            "MAIL_ACCOUNT_SERVER=false\n"
            "MAIL_ACCOUNT_SMTP_HOST=127.0.0.1\n",
            encoding="utf-8",
        )
        mailbox_env.write_text("MAILBOX_DOMAIN=selftest.localhost\n", encoding="utf-8")
        for key in env_keys:
            saved_env[key] = os.environ.get(key)
        os.environ.update(
            {
                "SECRET_ALERT_ACCOUNT_ENV": str(account_env),
                "SECRET_ALERT_MAILBOX_ENV": str(mailbox_env),
                "SECRET_ALERT_SMTP_HOST": "127.0.0.1",
                "SECRET_ALERT_SMTP_PORT": str(port),
                "SECRET_ALERT_SMTP_SECURITY": "plain",
                "SECRET_ALERT_SMTP_URL": "",
                "SECRET_ALERT_TO": "operator@selftest.localhost",
                "SECRET_ALERT_OPERATOR_EMAIL": "",
                "SECRET_ALERT_OPERATOR_FILE": str(work / "absent-operator"),
            }
        )
        alert_cmd = f"{shlex.quote(sys.executable)} {shlex.quote(str(alert_source))}"

        def make_repo(name: str, source_text: str, queue_tasks: list[dict]) -> Path:
            repo = work / name
            target = repo / AGENT_QUEUE_REL
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(source_text, encoding="utf-8")
            qpath = repo / QUEUE_REL
            qpath.parent.mkdir(parents=True, exist_ok=True)
            qpath.write_text(
                json.dumps({"tasks": queue_tasks}, indent=2) + "\n",
                encoding="utf-8",
            )
            return repo

        active_task = {
            "id": "operator-active-task",
            "repo": "nixos",
            "priority": "P000",
            "subagents": False,
            "task": "Operator task still pending.",
            "acceptance": "None yet.",
        }
        good_source = source.read_text(encoding="utf-8")
        # A run_task that only dispatches to its per-repo worker must not be
        # flagged: the cleanup/launch calls live one level down. Assert both
        # the live worker and a minimal dispatcher shape.
        assert "def run_task_in_repo(" in good_source
        assert static_review(good_source) == [], static_review(good_source)
        dispatcher_only = '''
from pathlib import Path

def run_task(task):
    run_task_in_repo(task)

def run_task_in_repo(task):
    try:
        write_p0_context()
        launcher()
        post_check()
        validate()
        consume_queue_entry()
    finally:
        cleanup_consumed_trigger()


def launcher():
    run_goal_rpc()


def post_check():
    pass

def validate():
    pass

def consume_queue_entry():
    remove_queue_task_from_file()
    push_branch()


def remove_queue_task_from_file():
    Path("q").replace(Path("q.tmp"))

def cleanup_consumed_trigger():
    Path("t").unlink()

def write_p0_context():
    pass

def write_goal_file():
    pass

def claim_trigger_file():
    pass

def push_branch():
    pass

def run_goal_rpc():
    pass
'''
        assert static_review(dispatcher_only) == [], static_review(dispatcher_only)
        # Genuine regressions inside the delegated worker must still fail
        # closed, even though run_task is only a dispatcher.
        assert static_review(
            dispatcher_only.replace("        consume_queue_entry()\n", "")
        ) == ["review: run_task does not call consume_queue_entry"]
        assert static_review(
            dispatcher_only.replace("        write_p0_context()\n", "")
        ) == ["review: run_task does not load the mandatory P0 doc context"]
        assert "review: run_task finally block does not call cleanup_consumed_trigger" in static_review(
            dispatcher_only.replace(
                "    try:\n        write_p0_context()\n        launcher()\n        post_check()\n        validate()\n        consume_queue_entry()\n    finally:\n        cleanup_consumed_trigger()\n",
                "    write_p0_context()\n    launcher()\n    post_check()\n    validate()\n    consume_queue_entry()\n",
            )
        )
        pass_state = work / "pass-state.json"
        pass_state.write_text(
            json.dumps({"tasks": {"older-done-task": {"status": "done"}}}),
            encoding="utf-8",
        )
        pass_goals = work / "pass-goals"
        pass_goals.mkdir()
        pass_jobs = work / "pass-jobs"
        pass_jobs.mkdir()
        pass_repo = make_repo("pass-repo", good_source, [active_task])
        pass_audit = work / "pass-audit.jsonl"
        rc = run_verification(
            pass_repo,
            state_file=pass_state,
            goals_dir=pass_goals,
            jobs_dir=pass_jobs,
            audit_file=pass_audit,
            alert_cmd=alert_cmd,
        )
        assert rc == 0, f"pass path returned {rc}"
        assert len(received) == 0, "pass path sent an email"
        pass_records = read_jsonl(pass_audit)
        assert any(
            r.get("event") == "p0_cleanup_verification" and r.get("status") == "pass"
            for r in pass_records
        ), "pass path did not write a pass audit record"

        broken_source = good_source
        start = broken_source.index("def remove_queue_task_from_file(")
        end = broken_source.index("def ensure_working_tree_clean", start)
        broken_source = (
            broken_source[:start]
            + "def remove_queue_task_from_file(path: Path, task_id: str) -> bool:\n"
            + "    return False\n\n\n"
            + broken_source[end:]
        )
        start = broken_source.index("def cleanup_consumed_trigger(")
        end = broken_source.index("def write_askpass(", start)
        broken_source = (
            broken_source[:start]
            + "def cleanup_consumed_trigger(goals_dir: Path, source_path: Path | None, archive_path: Path | None) -> None:\n"
            + "    return\n\n\n"
            + broken_source[end:]
        )
        broken_repo = make_repo("broken-repo", broken_source, [active_task])
        broken_audit = work / "broken-audit.jsonl"
        before_alerts = len(received)
        rc = run_verification(
            broken_repo,
            state_file=pass_state,
            goals_dir=work / "broken-goals",
            jobs_dir=pass_jobs,
            audit_file=broken_audit,
            alert_cmd=alert_cmd,
        )
        assert rc != 0, "broken cleanup was not detected"
        assert len(received) == before_alerts + 1, (
            f"broken cleanup sent {len(received) - before_alerts} alerts instead of 1"
        )
        broken_mail = received[-1]["data"]
        broken_msg = email.message_from_string(broken_mail)
        broken_body = (broken_msg.get_payload(decode=True) or b"").decode(
            "utf-8", "replace"
        )
        assert "queue cleanup verifier failure" in str(broken_msg.get("Subject", ""))
        assert (
            "cleanup_consumed_trigger" in broken_body
            or "remove_queue_task_from_file" in broken_body
        ), f"alert body missing cleanup evidence: {broken_body!r}"
        assert "operator@selftest.localhost" in broken_mail
        assert "://" not in broken_body, "private URL leaked into alert email"
        broken_records = read_jsonl(broken_audit)
        fail_records = [
            r
            for r in broken_records
            if r.get("event") == "p0_cleanup_verification" and r.get("status") == "fail"
        ]
        assert len(fail_records) == 1 and fail_records[0].get("findings"), (
            "broken cleanup did not write one failure audit record with evidence"
        )
        assert any(
            r.get("event") == "email_delivery" and r.get("status") == "sent"
            for r in broken_records
        ), "alert email delivery was not audited"
        broken_audit_text = "\n".join(
            json.dumps(r, sort_keys=True) for r in broken_records
        )
        assert "://" not in broken_audit_text, "private URL leaked into audit"

        stale_state = work / "stale-state.json"
        stale_state.write_text(
            json.dumps(
                {
                    "tasks": {
                        "stale-done-task": {"status": "done"},
                    }
                }
            ),
            encoding="utf-8",
        )
        stale_task = {
            "id": "stale-done-task",
            "repo": "nixos",
            "priority": "P000",
            "subagents": False,
            "task": "Already completed task left in queue.",
            "acceptance": "Should have been deleted when consumed.",
        }
        stale_repo = make_repo("stale-repo", good_source, [stale_task, active_task])
        stale_goals = work / "stale-goals"
        stale_goals.mkdir()
        (stale_goals / "stale-trigger.json").write_text(
            json.dumps(stale_task), encoding="utf-8"
        )
        stale_audit = work / "stale-audit.jsonl"
        stale_rem_state = work / "stale-remediation.json"
        stale_quarantine = work / "stale-quarantine"
        stale_lock = work / "stale.lock"
        stale_lock.write_text("", encoding="utf-8")
        before_alerts = len(received)
        rc = run_verification(
            stale_repo,
            state_file=stale_state,
            goals_dir=stale_goals,
            jobs_dir=pass_jobs,
            audit_file=stale_audit,
            alert_cmd=alert_cmd,
            remediation_state_file=stale_rem_state,
            quarantine_dir=stale_quarantine,
            lock_file=stale_lock,
            repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
        )
        assert rc != 0, "stale consumed task was not detected"
        # Stale remediation sends: one immediate alert + one follow-up.
        assert len(received) == before_alerts + 2, (
            f"stale remediation sent {len(received) - before_alerts} alerts instead of 2"
        )
        stale_mail = received[before_alerts]["data"]
        stale_msg = email.message_from_string(stale_mail)
        stale_body = (stale_msg.get_payload(decode=True) or b"").decode(
            "utf-8", "replace"
        )
        assert "stale-done-task" in stale_body, f"stale mail missing task: {stale_body!r}"
        assert "stale consumed task remains active" in stale_body, (
            f"stale mail missing evidence: {stale_body!r}"
        )
        assert "stale-trigger.json" in stale_body, f"stale mail missing trigger: {stale_body!r}"
        assert "://" not in stale_body, f"URL leaked into stale mail: {stale_body!r}"
        followup_mail = received[before_alerts + 1]["data"]
        followup_msg = email.message_from_string(followup_mail)
        followup_body = (followup_msg.get_payload(decode=True) or b"").decode(
            "utf-8", "replace"
        )
        assert "result: fixed" in followup_body, (
            f"follow-up missing fixed result: {followup_body!r}"
        )
        assert "://" not in followup_body, "URL leaked into followup"
        # Cleanup actually pruned the stale entry and quarantined the trigger,
        # preserving the operator's active entry verbatim.
        after_queue = json.loads((stale_repo / QUEUE_REL).read_text(encoding="utf-8"))
        after_ids = [t["id"] for t in after_queue["tasks"]]
        assert after_ids == ["operator-active-task"], (
            f"stale prune broke queue: {after_ids}"
        )
        assert not (stale_goals / "stale-trigger.json").exists(), (
            "stale trigger was not quarantined"
        )
        quarantined = list(stale_quarantine.iterdir())
        assert len(quarantined) == 1 and "stale-trigger.json" in quarantined[0].name, (
            f"stale trigger not archived: {quarantined}"
        )
        stale_records = read_jsonl(stale_audit)
        stale_fail = [
            r
            for r in stale_records
            if r.get("event") == "p0_cleanup_verification" and r.get("status") == "fail"
        ]
        assert len(stale_fail) == 1 and stale_fail[0].get("findings"), (
            f"stale audit missing failure: {stale_records!r}"
        )
        assert any(
            r.get("event") == "p0_cleanup_remediation_cleanup"
            and r.get("status") == "fixed"
            for r in stale_records
        ), f"stale cleanup not audited: {stale_records!r}"

        # ---- Idempotent rerun: same stale state, second run sends NO new
        # alerts (dedup) and does not re-prune/corrupt.
        rc2 = run_verification(
            stale_repo,
            state_file=stale_state,
            goals_dir=stale_goals,
            jobs_dir=pass_jobs,
            audit_file=stale_audit,
            alert_cmd=alert_cmd,
            remediation_state_file=stale_rem_state,
            quarantine_dir=stale_quarantine,
            lock_file=stale_lock,
            repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
        )
        assert len(received) == before_alerts + 2, (
            f"idempotent rerun sent extra alerts: {len(received) - before_alerts - 2}"
        )
        assert before_alerts + 2 == len(received)

        # ---- Active worker lock: mutation refused, bounded fixer dispatched.
        locked_state = work / "locked-state.json"
        locked_state.write_text(
            json.dumps({"tasks": {"locked-stale-task": {"status": "done"}}}),
            encoding="utf-8",
        )
        locked_task = dict(stale_task)
        locked_task["id"] = "locked-stale-task"
        locked_repo = make_repo("locked-repo", good_source, [locked_task, active_task])
        locked_goals = work / "locked-goals"
        locked_goals.mkdir()
        locked_audit = work / "locked-audit.jsonl"
        locked_lock = work / "locked.lock"
        locked_lock.write_text("", encoding="utf-8")
        # Hold the worker lock for the duration (simulates a live worker).
        lock_handle = locked_lock.open("r+")
        fcntl.flock(lock_handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fixer_marker = work / "fixer-dispatched.txt"
        fixer_cmd = (
            f"{shlex.quote(sys.executable)} -c "
            f"{shlex.quote('import os,pathlib; pathlib.Path(' + repr(str(fixer_marker)) + ').write_text(os.environ.get("P0_CLEANUP_FIXER_CONTEXT", ""))')}"
        )
        before_locked = len(received)
        locked_rem_state_file = work / "locked-remediation.json"
        locked_rem_state_file.write_text(
            json.dumps(
                {
                    "fingerprint": "previous-stale-finding",
                    "fixer_depth": MAX_FIXER_DEPTH,
                    "fixer_dispatch": {
                        "previous-stale-finding": {"status": "dispatched"}
                    },
                }
            ),
            encoding="utf-8",
        )
        try:
            rc = run_verification(
                locked_repo,
                state_file=locked_state,
                goals_dir=locked_goals,
                jobs_dir=pass_jobs,
                audit_file=locked_audit,
                alert_cmd=alert_cmd,
                remediation_state_file=locked_rem_state_file,
                quarantine_dir=work / "locked-quarantine",
                lock_file=locked_lock,
                repair_cmd=fixer_cmd,
            )
        finally:
            fcntl.flock(lock_handle, fcntl.LOCK_UN)
            lock_handle.close()
        assert rc != 0, "locked stale task should still fail verification"
        # Refusal: the queue must be untouched while the worker lock is held.
        locked_queue = json.loads((locked_repo / QUEUE_REL).read_text(encoding="utf-8"))
        assert [t["id"] for t in locked_queue["tasks"]] == ["locked-stale-task", "operator-active-task"], (
            f"locked queue was mutated: {locked_queue['tasks']!r}"
        )
        # Bounded fixer must have been dispatched because cleanup was refused.
        assert fixer_marker.is_file(), "refused cleanup did not dispatch fixer"
        assert fixer_marker.read_text(encoding="utf-8").strip(), "fixer got empty context"
        locked_records = read_jsonl(locked_audit)
        assert any(
            r.get("event") == "p0_cleanup_remediation_cleanup"
            and r.get("status") == "refused"
            for r in locked_records
        ), f"lock refusal not audited: {locked_records!r}"
        assert any(
            r.get("event") == "p0_cleanup_fixer_dispatch"
            and r.get("status") == "dispatched"
            for r in locked_records
        ), f"fixer dispatch not audited: {locked_records!r}"

        # ---- Concurrent-worker/Px race: a worker thread grabs the lock midway
        # through detection; the remediation must observe the held lock and
        # refuse every mutation (queue + triggers untouched).
        race_state = work / "race-state.json"
        race_state.write_text(
            json.dumps({"tasks": {"race-stale-task": {"status": "done"}}}),
            encoding="utf-8",
        )
        race_task = dict(stale_task)
        race_task["id"] = "race-stale-task"
        race_repo = make_repo("race-repo", good_source, [race_task, active_task])
        race_goals = work / "race-goals"
        race_goals.mkdir()
        (race_goals / "race-trigger.json").write_text(
            json.dumps(race_task), encoding="utf-8"
        )
        race_lock = work / "race.lock"
        race_lock.write_text("", encoding="utf-8")
        race_ok = work / "race-ok.txt"
        race_release = work / "race-release.txt"
        race_script = (
            "import fcntl,os,time\n"
            "h=open(" + repr(str(race_lock)) + ",'r+')\n"
            "fcntl.flock(h, fcntl.LOCK_EX)\n"
            "open(" + repr(str(race_ok)) + ",'w').write('held')\n"
            "deadline=time.time()+30\n"
            "while time.time()<deadline and not os.path.exists("
            + repr(str(race_release))
            + "): time.sleep(0.05)\n"
            "fcntl.flock(h, fcntl.LOCK_UN)\n"
            "h.close()\n"
        )
        holder = subprocess.Popen([sys.executable, "-c", race_script])
        for _ in range(50):
            if race_ok.is_file():
                break
            time.sleep(0.05)
        assert race_ok.is_file(), "race lock holder did not start"
        try:
            assert worker_lock_held(race_lock) is True, "lock probe missed held lock"
            race_rem = work / "race-remediation.json"
            race_quarantine = work / "race-quarantine"
            race_record = remediate_stale_state(
                race_repo,
                state_file=race_state,
                goals_dir=race_goals,
                audit_file=work / "race-audit.jsonl",
                alert_cmd=alert_cmd,
                remediation_state_file=race_rem,
                quarantine_dir=race_quarantine,
                lock_file=race_lock,
                repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
            )
            assert race_record["lock_held"] is True, race_record
            assert race_record["cleanup_status"] == "refused-lock-held", race_record
            race_queue = json.loads((race_repo / QUEUE_REL).read_text(encoding="utf-8"))
            assert [t["id"] for t in race_queue["tasks"]] == [
                "race-stale-task",
                "operator-active-task",
            ], f"race mutated queue: {race_queue['tasks']!r}"
            assert (race_goals / "race-trigger.json").exists(), (
                "race quarantined trigger while worker lock held"
            )
        finally:
            race_release.write_text("release\n", encoding="utf-8")
            try:
                holder.wait(timeout=10)
            except subprocess.TimeoutExpired:
                holder.terminate()
                holder.wait(timeout=5)

        # State changes between detection/alert and the locked mutation must
        # be revalidated: a task that became active must not be pruned from the
        # earlier stale snapshot.
        reval_state = work / "reval-state.json"
        reval_state.write_text(
            json.dumps({"tasks": {"reval-task": {"status": "done"}}}),
            encoding="utf-8",
        )
        reval_task = dict(stale_task)
        reval_task["id"] = "reval-task"
        reval_repo = make_repo("reval-repo", good_source, [reval_task, active_task])
        reval_goals = work / "reval-goals"
        reval_goals.mkdir()
        reval_lock = work / "reval.lock"
        reval_lock.write_text("", encoding="utf-8")
        saved_reval_send = send_remediation_alert

        def mutating_send(**kwargs):
            if kwargs.get("kind") == "cleanup-stale-notice":
                reval_state.write_text(
                    json.dumps({"tasks": {"reval-task": {"status": "running"}}}),
                    encoding="utf-8",
                )
            return True

        send_remediation_alert = mutating_send
        try:
            reval_record = remediate_stale_state(
                reval_repo,
                state_file=reval_state,
                goals_dir=reval_goals,
                audit_file=work / "reval-audit.jsonl",
                alert_cmd="true",
                remediation_state_file=work / "reval-remediation.json",
                quarantine_dir=work / "reval-quarantine",
                lock_file=reval_lock,
                repair_cmd="true",
            )
        finally:
            send_remediation_alert = saved_reval_send
        reval_queue = json.loads(reval_repo.joinpath(QUEUE_REL).read_text(encoding="utf-8"))
        assert reval_queue["tasks"] == [reval_task, active_task], (
            f"cleanup pruned a task that became active during alerting: {reval_queue['tasks']!r}"
        )
        assert reval_record["pruned"] == [], reval_record

        # Invalid queue JSON appearing before the locked mutation must fail
        # closed (no "fixed" claim, no mutation, fixer escalation).
        badq_state = work / "badq-state.json"
        badq_state.write_text(
            json.dumps({"tasks": {"badq-task": {"status": "done"}}}),
            encoding="utf-8",
        )
        badq_task = dict(stale_task)
        badq_task["id"] = "badq-task"
        badq_repo = make_repo("badq-repo", good_source, [badq_task, active_task])
        badq_goals = work / "badq-goals"
        badq_goals.mkdir()
        badq_lock = work / "badq.lock"
        badq_lock.write_text("", encoding="utf-8")
        saved_badq_send = send_remediation_alert

        def corrupting_send(**kwargs):
            if kwargs.get("kind") == "cleanup-stale-notice":
                (badq_repo / QUEUE_REL).write_text("{not-json", encoding="utf-8")
            return True

        send_remediation_alert = corrupting_send
        try:
            badq_record = remediate_stale_state(
                badq_repo,
                state_file=badq_state,
                goals_dir=badq_goals,
                audit_file=work / "badq-audit.jsonl",
                alert_cmd="true",
                remediation_state_file=work / "badq-remediation.json",
                quarantine_dir=work / "badq-quarantine",
                lock_file=badq_lock,
                repair_cmd="true",
            )
        finally:
            send_remediation_alert = saved_badq_send
        assert badq_record["cleanup_status"] == "failed", badq_record
        assert badq_record["result"] == "escalated", badq_record
        assert badq_record["pruned"] == [], badq_record
        assert (badq_repo / QUEUE_REL).read_text(encoding="utf-8") == "{not-json", (
            "invalid queue was mutated instead of failing closed"
        )
        badq_records = read_jsonl(work / "badq-audit.jsonl")
        assert any(
            r.get("event") == "p0_cleanup_remediation_cleanup"
            and r.get("status") == "failed"
            and "unreadable or invalid" in str(r.get("reason", ""))
            for r in badq_records
        ), f"invalid fresh queue not audited as failed: {badq_records!r}"

        # ---- Failed cleanup (broken prune) also escalates to the fixer.
        fail_state = work / "fail-state.json"
        fail_state.write_text(
            json.dumps({"tasks": {"fail-stale-task": {"status": "done"}}}),
            encoding="utf-8",
        )
        fail_task = dict(stale_task)
        fail_task["id"] = "fail-stale-task"
        fail_repo = make_repo("fail-repo", good_source, [fail_task, active_task])
        fail_goals = work / "fail-goals"
        fail_goals.mkdir()
        fail_lock = work / "fail.lock"
        fail_lock.write_text("", encoding="utf-8")
        fail_audit = work / "fail-audit.jsonl"
        fail_marker = work / "fail-fixer.txt"
        fail_py = (
            "import os,pathlib; pathlib.Path("
            + repr(str(fail_marker))
            + ').write_text(os.environ.get("P0_CLEANUP_FIXER_CONTEXT", ""))'
        )
        fail_fixer_cmd = (
            f"{shlex.quote(sys.executable)} -c {shlex.quote(fail_py)}"
        )
        # Force the deterministic prune to fail so cleanup escalates.
        saved_prune = prune_queue_entries
        prune_queue_entries = lambda *_a, **_k: (_ for _ in ()).throw(OSError("injected prune failure"))
        try:
            fail_rc = run_verification(
                fail_repo,
                state_file=fail_state,
                goals_dir=fail_goals,
                jobs_dir=pass_jobs,
                audit_file=fail_audit,
                alert_cmd=alert_cmd,
                remediation_state_file=work / "fail-remediation.json",
                quarantine_dir=work / "fail-quarantine",
                lock_file=fail_lock,
                repair_cmd=fail_fixer_cmd,
            )
        finally:
            prune_queue_entries = saved_prune
        assert fail_rc != 0
        assert fail_marker.is_file(), "failed cleanup did not escalate to fixer"

        # Failed/pending alerts must be retried (not deduplicated as sent).
        retry_state = work / "retry-state.json"
        retry_state.write_text(
            json.dumps({"tasks": {"retry-stale": {"status": "done"}}}),
            encoding="utf-8",
        )
        retry_task = dict(stale_task)
        retry_task["id"] = "retry-stale"
        retry_repo = make_repo("retry-repo", good_source, [retry_task, active_task])
        retry_goals = work / "retry-goals"
        retry_goals.mkdir()
        retry_lock = work / "retry.lock"
        retry_lock.write_text("", encoding="utf-8")
        retry_handle = retry_lock.open("r+")
        fcntl.flock(retry_handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        retry_calls: list[dict] = []
        saved_send = send_remediation_alert

        def fake_retry_send(**kwargs):
            retry_calls.append(kwargs)
            return len(retry_calls) > 2

        send_remediation_alert = fake_retry_send
        try:
            for _ in range(3):
                remediate_stale_state(
                    retry_repo,
                    state_file=retry_state,
                    goals_dir=retry_goals,
                    audit_file=work / "retry-audit.jsonl",
                    alert_cmd="true",
                    remediation_state_file=work / "retry-remediation.json",
                    quarantine_dir=work / "retry-quarantine",
                    lock_file=retry_lock,
                    repair_cmd="true",
                )
        finally:
            send_remediation_alert = saved_send
            fcntl.flock(retry_handle, fcntl.LOCK_UN)
            retry_handle.close()
        assert len(retry_calls) == 4, (
            f"failed alerts were deduplicated instead of retried: {len(retry_calls)}"
        )

        # Ambiguous terminal-marked queue entry (no terminal ledger state) is
        # never silently pruned; it is preserved verbatim and escalated.
        amb_state = work / "amb-state.json"
        amb_state.write_text(
            json.dumps(
                {"tasks": {"amb-task": {"status": "failed", "error": "retry later"}}}
            ),
            encoding="utf-8",
        )
        amb_task = dict(stale_task)
        amb_task["id"] = "amb-task"
        amb_task["status"] = "done"
        amb_repo = make_repo("amb-repo", good_source, [amb_task, active_task])
        amb_goals = work / "amb-goals"
        amb_goals.mkdir()
        amb_findings, _ = check_live_state(
            amb_repo, amb_state, amb_goals, pass_jobs
        )
        assert any(
            "terminal-marked instead of deleted: task=amb-task" in f
            for f in amb_findings
        ), f"ambiguous terminal queue entry not reported: {amb_findings}"
        amb_record = remediate_stale_state(
            amb_repo,
            state_file=amb_state,
            goals_dir=amb_goals,
            audit_file=work / "amb-audit.jsonl",
            alert_cmd=alert_cmd,
            remediation_state_file=work / "amb-remediation.json",
            quarantine_dir=work / "amb-quarantine",
            lock_file=work / "amb.lock",
            repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
        )
        assert amb_record["cleanup_status"] == "failed", amb_record
        amb_queue = json.loads((amb_repo / QUEUE_REL).read_text(encoding="utf-8"))
        assert amb_queue["tasks"] == [amb_task, active_task], (
            f"ambiguous terminal queue entry was mutated: {amb_queue['tasks']!r}"
        )
        amb_records = read_jsonl(work / "amb-audit.jsonl")
        assert any(
            r.get("event") == "p0_cleanup_remediation_cleanup"
            and r.get("status") == "failed"
            for r in amb_records
        ), f"ambiguous terminal escalation not audited: {amb_records!r}"

        # Mutation actually holds the worker lock, closing the detect/mutate race.
        lockcheck_state = work / "lockcheck-state.json"
        lockcheck_state.write_text(
            json.dumps({"tasks": {"lockcheck-stale": {"status": "done"}}}),
            encoding="utf-8",
        )
        lockcheck_task = dict(stale_task)
        lockcheck_task["id"] = "lockcheck-stale"
        lockcheck_repo = make_repo(
            "lockcheck-repo", good_source, [lockcheck_task, active_task]
        )
        lockcheck_goals = work / "lockcheck-goals"
        lockcheck_goals.mkdir()
        lockcheck_lock = work / "lockcheck.lock"
        lockcheck_lock.write_text("", encoding="utf-8")
        lock_seen: list[bool] = []
        saved_prune_lock = prune_queue_entries

        def checking_prune(queue_path, ids):
            probe = lockcheck_lock.open("r+")
            try:
                try:
                    fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    lock_seen.append(False)
                    fcntl.flock(probe, fcntl.LOCK_UN)
                except BlockingIOError:
                    lock_seen.append(True)
            finally:
                probe.close()
            return saved_prune_lock(queue_path, ids)

        prune_queue_entries = checking_prune
        try:
            remediate_stale_state(
                lockcheck_repo,
                state_file=lockcheck_state,
                goals_dir=lockcheck_goals,
                audit_file=work / "lockcheck-audit.jsonl",
                alert_cmd="true",
                remediation_state_file=work / "lockcheck-remediation.json",
                quarantine_dir=work / "lockcheck-quarantine",
                lock_file=lockcheck_lock,
                repair_cmd="true",
            )
        finally:
            prune_queue_entries = saved_prune_lock
        assert lock_seen == [True], f"cleanup mutated without holding lock: {lock_seen}"

        # Redaction: no URL/secret in any remediation alert or audit.
        assert all("://" not in r.get("data", "") for r in received), (
            "private URL leaked into remediation mail"
        )
        remediation_audit_text = "\n".join(
            json.dumps(r, sort_keys=True)
            for r in read_jsonl(stale_audit) + read_jsonl(locked_audit) + read_jsonl(fail_audit)
        )
        assert "://" not in remediation_audit_text, "URL leaked into remediation audit"

        # Fixer loop guard: a fixer-created finding must NOT re-dispatch.
        loop_state = {"fixer_depth": 0}
        loop_ok, loop_note = dispatch_fixer_agent(
            repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
            state=loop_state,
            finding_key="deadbeefdeadbeefdeadbeefdeadbeef",
            finding_ids=["loop-finding"],
            stale_context=f"{FIXER_FINDING_PREFIX}stale cleanup failed: loop-finding",
        )
        assert loop_ok is False and "fixer-created" in loop_note, (
            f"fixer loop guard failed: {loop_ok} {loop_note}"
        )
        # Depth guard: once depth hits max, further dispatch refused.
        depth_ok, depth_note = dispatch_fixer_agent(
            repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
            state={"fixer_depth": MAX_FIXER_DEPTH},
            finding_key="freshkeyfreshkeyfreshkeyfreshkey",
            finding_ids=["depth-finding"],
            stale_context="stale cleanup failed: depth-finding",
        )
        assert depth_ok is False and "depth" in depth_note, (
            f"fixer depth guard failed: {depth_ok} {depth_note}"
        )

        # Detection excludes valid pending task and retry-cooldown entry.
        mixed_state = work / "mixed-state.json"
        mixed_state.write_text(json.dumps({
            "tasks": {
                "cooldown-task": {"status": "failed", "error": "retry later"},
                "blocked-task": {"status": "blocked", "blocked": True},
                "running-task": {"status": "running"},
                "done-task": {"status": "done"},
            }
        }), encoding="utf-8")
        mixed_tasks = [
            {"id": "valid-pending", "repo": "nixos", "priority": "P000", "subagents": False, "task": "pending", "acceptance": "ok"},
            {"id": "cooldown-task", "repo": "nixos", "priority": "P000", "subagents": False, "task": "retry", "acceptance": "ok"},
            {"id": "blocked-task", "repo": "nixos", "priority": "P000", "subagents": False, "task": "blocked", "acceptance": "ok"},
            {"id": "running-task", "repo": "nixos", "priority": "P000", "subagents": False, "task": "active", "acceptance": "ok"},
            {"id": "done-task", "repo": "nixos", "priority": "P000", "subagents": False, "task": "done", "acceptance": "ok"},
        ]
        mixed_repo = make_repo("mixed-repo", good_source, mixed_tasks)
        mixed_goals = work / "mixed-goals"
        mixed_goals.mkdir()
        for trigger_task in mixed_tasks[1:]:
            (mixed_goals / f"{trigger_task['id']}.json").write_text(
                json.dumps(trigger_task), encoding="utf-8"
            )
        mixed_findings, _ = check_live_state(mixed_repo, mixed_state, mixed_goals, pass_jobs)
        assert any("done-task" in f for f in mixed_findings), "stale done-task not flagged"
        assert not any("valid-pending" in f for f in mixed_findings), "pending task wrongly flagged"
        assert not any("cooldown-task" in f for f in mixed_findings), "cooldown task wrongly flagged"
        assert not any("blocked-task" in f for f in mixed_findings), "blocked task wrongly flagged"
        assert not any("running-task" in f for f in mixed_findings), "running task wrongly flagged"
        assert not any(
            f.startswith("consumed goal/trigger") and ("cooldown-task" in f or "blocked-task" in f)
            for f in mixed_findings
        ), f"retryable trigger flagged as consumed stale state: {mixed_findings}"
        mixed_stale_triggers = find_stale_triggers(
            mixed_goals,
            {
                "cooldown-task": {"status": "failed"},
                "blocked-task": {"status": "blocked"},
                "running-task": {"status": "running"},
                "done-task": {"status": "done"},
            },
        )
        assert [p.name for p, _tid, _s in mixed_stale_triggers] == ["done-task.json"], (
            f"only consumed triggers may be quarantined: {mixed_stale_triggers}"
        )
        mixed_lock = work / "mixed.lock"
        mixed_lock.write_text("", encoding="utf-8")
        mixed_record = remediate_stale_state(
            mixed_repo,
            state_file=mixed_state,
            goals_dir=mixed_goals,
            audit_file=work / "mixed-audit.jsonl",
            alert_cmd="true",
            remediation_state_file=work / "mixed-remediation.json",
            quarantine_dir=work / "mixed-quarantine",
            lock_file=mixed_lock,
            repair_cmd="true",
        )
        assert mixed_record["quarantined"] == ["done-task.json"], mixed_record
        assert {
            p.name for p in mixed_goals.iterdir()
        } == {"cooldown-task.json", "blocked-task.json", "running-task.json"}, (
            "remediation quarantined a failed/blocked pending trigger"
        )

        # Protected/operator entry preserved verbatim through remediation.
        protect_entry = {
            "id": "operator-protected-task",
            "repo": "nixos",
            "priority": "P000",
            "subagents": False,
            "requester": "operator",
            "origin": "manual",
            "task": "Operator-owned protected work.",
            "acceptance": "Keep verbatim.",
            "protected": True,
        }
        protect_state = work / "protect-state.json"
        protect_state.write_text(json.dumps({"tasks": {
            "stale-prune": {"status": "done"},
        }}), encoding="utf-8")
        protect_repo = make_repo("protect-repo", good_source, [
            {"id": "stale-prune", "repo": "nixos", "priority": "P000", "subagents": False, "task": "stale", "acceptance": "ok"},
            protect_entry,
        ])
        protect_goals = work / "protect-goals"
        protect_goals.mkdir()
        protect_lock = work / "protect.lock"
        protect_lock.write_text("", encoding="utf-8")
        protect_rc = run_verification(
            protect_repo,
            state_file=protect_state,
            goals_dir=protect_goals,
            jobs_dir=pass_jobs,
            audit_file=work / "protect-audit.jsonl",
            alert_cmd=alert_cmd,
            remediation_state_file=work / "protect-remediation.json",
            quarantine_dir=work / "protect-quarantine",
            lock_file=protect_lock,
            repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
        )
        assert protect_rc != 0
        protect_queue = json.loads((protect_repo / QUEUE_REL).read_text(encoding="utf-8"))
        assert protect_queue["tasks"] == [protect_entry], (
            f"protected operator entry not preserved verbatim: {protect_queue['tasks']!r}"
        )

        policy_state = work / "policy-state.json"
        policy_state.write_text(
            json.dumps(
                {
                    "tasks": {
                        "policy-rejected-task": {
                            "status": "failed",
                            "error": "push policy rejected: non-P000-P099 priority P100 may not push directly to main",
                        },
                    }
                }
            ),
            encoding="utf-8",
        )
        policy_task = {
            "id": "policy-rejected-task",
            "repo": "nixos",
            "priority": "P100",
            "subagents": False,
            "task": "P100 task awaiting routing to a preprod/task branch.",
            "acceptance": "Route via branch/PR and re-queue.",
        }
        policy_repo = make_repo("policy-repo", good_source, [policy_task])
        policy_goals = work / "policy-goals"
        policy_goals.mkdir()
        policy_findings, _policy_evidence = check_live_state(
            policy_repo, policy_state, policy_goals, pass_jobs
        )
        assert policy_findings == [], (
            "policy-rejected unconsumed task falsely flagged as stale: "
            f"{policy_findings}"
        )

        # A dirty persistent checkout behind origin/main still has a task that
        # was already consumed remotely; it must not be reported stale.
        with isolated_git_env(work):
            bare_stale, _remotes_stale = make_bare_repo(
                work,
                "stale-checkout",
                [stale_task, active_task],
                (AGENT_QUEUE_REL,),
            )
            local_repo = work / "stale-checkout-local"
            git_proc(["clone", "-q", str(bare_stale), str(local_repo)])
            pusher = work / "stale-checkout-pusher"
            git_proc(["clone", "-q", str(bare_stale), str(pusher)])
            q_remote = pusher / QUEUE_REL
            q_remote.write_text(
                json.dumps({"tasks": [active_task]}, indent=2) + "\n",
                encoding="utf-8",
            )
            git_proc(["add", "-A"], cwd=pusher)
            git_proc(["commit", "-q", "-m", "consume stale task"], cwd=pusher)
            git_proc(["push", "-q", "origin", "HEAD:refs/heads/main"], cwd=pusher)
            git_proc(["fetch", "-q", "origin"], cwd=local_repo)
            # Simulate a dirty unrelated file that keeps the checkout stale.
            (local_repo / "flake.lock").write_text("dirty\n", encoding="utf-8")
            stale_checkout_findings, stale_checkout_evidence = check_live_state(
                local_repo,
                stale_state,
                work / "stale-checkout-goals",
                pass_jobs,
            )
            assert stale_checkout_findings == [], (
                "stale local checkout queue falsely flagged as live stale state: "
                f"{stale_checkout_findings}"
            )
            assert any(
                "origin/main" in item for item in stale_checkout_evidence
            ), f"live check did not use origin/main queue: {stale_checkout_evidence!r}"
            # Remediation must judge the authoritative queue too: when the
            # consumed branch consumed the task, the lagging local mirror must
            # not be pruned (that would dirty the mirror, not fix origin).
            behind_clean_state = work / "stale-checkout-state.json"
            behind_clean_state.write_text(
                json.dumps({"tasks": {"stale-done-task": {"status": "done"}}}),
                encoding="utf-8",
            )
            behind_lock = work / "stale-checkout.lock"
            behind_lock.write_text("", encoding="utf-8")
            behind_goals = work / "stale-checkout-goals"
            behind_goals.mkdir(exist_ok=True)
            behind_record = remediate_stale_state(
                local_repo,
                state_file=behind_clean_state,
                goals_dir=behind_goals,
                audit_file=work / "stale-checkout-audit.jsonl",
                alert_cmd="true",
                remediation_state_file=work / "stale-checkout-remediation.json",
                quarantine_dir=work / "stale-checkout-quarantine",
                lock_file=behind_lock,
                repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
            )
            assert behind_record["result"] == "clean", (
                "stale local mirror wrongly triggered remediation: "
                f"{behind_record}"
            )
            behind_queue = json.loads(
                (local_repo / QUEUE_REL).read_text(encoding="utf-8")
            )
            assert [t["id"] for t in behind_queue["tasks"]] == [
                "stale-done-task",
                "operator-active-task",
            ], f"remediation mutated the lagging mirror: {behind_queue['tasks']!r}"

            # ---- Concurrent done-consumption race: the worker finished and
            # consumed the task (ledger status done, queue entry removed on the
            # pushed branch) while a run started just before still saw it active.
            # The consumed branch must win: no stale alert, no mutation.
            race_bare, _race_remotes = make_bare_repo(
                work,
                "consumed-race",
                [race_task, active_task],
                (AGENT_QUEUE_REL,) + ("docs/p0xx-breakglass.md", "docs/agent-watchers.md", "agent-queue/README.md"),
            )
            race_local = work / "consumed-race-local"
            git_proc(["clone", "-q", str(race_bare), str(race_local)])
            (race_local / AGENT_QUEUE_REL).write_text(
                good_source, encoding="utf-8"
            )
            git_proc(["add", "-A"], cwd=race_local)
            git_proc(
                ["commit", "-q", "-m", "worker source"], cwd=race_local
            )
            git_proc(
                ["push", "-q", "origin", "HEAD:refs/heads/main"], cwd=race_local
            )
            race_pusher = work / "consumed-race-pusher"
            git_proc(["clone", "-q", str(race_bare), str(race_pusher)])
            q_race = race_pusher / QUEUE_REL
            q_race.write_text(
                json.dumps({"tasks": [active_task]}, indent=2) + "\n",
                encoding="utf-8",
            )
            git_proc(["add", "-A"], cwd=race_pusher)
            git_proc(["commit", "-q", "-m", "consume done task"], cwd=race_pusher)
            git_proc(
                ["push", "-q", "origin", "HEAD:refs/heads/main"], cwd=race_pusher
            )
            # The local mirror was fetched before consumption and is behind.
            git_proc(["fetch", "-q", "origin"], cwd=race_local)
            race_state = work / "consumed-race-state.json"
            race_state.write_text(
                json.dumps({"tasks": {"race-stale-task": {"status": "done"}}}),
                encoding="utf-8",
            )
            race_goals = work / "consumed-race-goals"
            race_goals.mkdir()
            race_audit = work / "consumed-race-audit.jsonl"
            before_race_alerts = len(received)
            race_rc = run_verification(
                race_local,
                state_file=race_state,
                goals_dir=race_goals,
                jobs_dir=pass_jobs,
                audit_file=race_audit,
                alert_cmd=alert_cmd,
                remediation_state_file=work / "consumed-race-remediation.json",
                quarantine_dir=work / "consumed-race-quarantine",
                lock_file=work / "consumed-race.lock",
                repair_cmd=f"{shlex.quote(sys.executable)} -c 'pass'",
            )
            assert race_rc == 0, (
                f"done-consumed race reported failure rc={race_rc}"
            )
            assert len(received) == before_race_alerts, (
                f"done-consumed race sent an alert: {len(received) - before_race_alerts}"
            )
            race_queue = json.loads((race_local / QUEUE_REL).read_text(encoding="utf-8"))
            assert [t["id"] for t in race_queue["tasks"]] == [
                "race-stale-task",
                "operator-active-task",
            ], f"done-consumed race mutated the mirror: {race_queue['tasks']!r}"
            assert not any(
                r.get("event") == "p0_cleanup_remediation_alert"
                for r in read_jsonl(race_audit)
            ), "done-consumed race sent a remediation alert"
        assert all(
            "operator@selftest.localhost" in item["data"] for item in received
        ), f"test email not addressed to mock operator: {[item['data'] for item in received]!r}"
        print(
            "p0-cleanup-verifier self-test passed: pass path sends no email; "
            "broken cleanup triggers one redacted alert; stale consumed "
            "queue/trigger remediation sends immediate+followup redacted alerts, "
            "prunes terminal entries, quarantines stale triggers, preserves "
            "operator/pending/cooldown/protected entries, is idempotent on rerun, "
            "refuses mutation and dispatches a bounded fixer while the worker "
            "lock is held, escalates on failed cleanup, enforces fixer loop/depth "
            "guards, ignores a stale local checkout behind origin/main and never "
            "prunes it, fails closed on missing consume/P0-context/finally "
            "cleanup inside the run_task_in_repo wrapper, ignores a concurrent "
            "done-consumption race without alerting or mutating, and audits "
            "every action with no URL/secret leakage"
        )
        return 0
    except Exception as exc:
        print(
            f"p0-cleanup-verifier self-test FAILED: {sanitize(exc)}",
            file=sys.stderr,
        )
        return 1
    finally:
        if stop is not None:
            stop.set()
        if listener is not None:
            try:
                listener.close()
            except OSError:
                pass
        for key, value in saved_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        shutil.rmtree(work, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=DEFAULT_REPO)
    parser.add_argument("--queue-repo", default=DEFAULT_QUEUE_REPO)
    parser.add_argument("--state", default=str(DEFAULT_STATE_DIR / "state.json"))
    parser.add_argument("--goals-dir", default=str(DEFAULT_GOALS_DIR))
    parser.add_argument("--jobs-dir", default=str(DEFAULT_STATE_DIR / "jobs"))
    parser.add_argument("--audit-file", default=DEFAULT_AUDIT_FILE)
    parser.add_argument("--alert-cmd", default=DEFAULT_ALERT_CMD)
    parser.add_argument("--remediation-state", default=DEFAULT_REMEDIATION_STATE)
    parser.add_argument("--quarantine-dir", default=DEFAULT_QUARANTINE_DIR)
    parser.add_argument("--lock-file", default=DEFAULT_LOCK_FILE)
    parser.add_argument("--repair-cmd", default=DEFAULT_REPAIR_CMD)
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args(argv)
    if args.selftest:
        return selftest()
    return run_verification(
        Path(args.repo),
        state_file=Path(args.state),
        goals_dir=Path(args.goals_dir),
        jobs_dir=Path(args.jobs_dir),
        audit_file=Path(args.audit_file),
        alert_cmd=args.alert_cmd,
        remediation_state_file=Path(args.remediation_state),
        quarantine_dir=Path(args.quarantine_dir),
        lock_file=Path(args.lock_file),
        repair_cmd=args.repair_cmd,
        queue_repo=Path(args.queue_repo),
    )


if __name__ == "__main__":
    raise SystemExit(main())
