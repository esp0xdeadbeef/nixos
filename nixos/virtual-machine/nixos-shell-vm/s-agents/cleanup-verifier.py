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
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_REPO = os.environ.get(
    "P0_CLEANUP_VERIFIER_REPO", "/persist/home/deadbeef/github/nixos"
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
FIX_TASK_ID = "p0-rpc-goal-runner"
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
        lines: dict[str, int] = {}
        for line, name in calls:
            lines.setdefault(name, line)
        # The worker launches goals through a segment worker (run_segments ->
        # execute_segment -> run_goal_rpc) or, on older revisions, directly via
        # run_goal_rpc. Resolve either path transitively.
        launch_lines = reachable("run_task", {"run_goal_rpc", "execute_segment"})
        if "run_goal_rpc" not in launch_lines and "execute_segment" not in launch_lines:
            findings.append("review: run_task does not call run_goal_rpc")
        # Ordering must be compared at run_task's own launch call site, not at
        # the transitive callee's line elsewhere in the file.
        direct_launch = [
            line
            for line, name in calls
            if name in {"run_goal_rpc", "run_segments", "translate_task_segments", "execute_segment"}
        ]
        launch_line = min(direct_launch) if direct_launch else None
        test_lines = [
            line
            for line, name in calls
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
        for node in ast.walk(run_task):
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
                    assert entry["status"] == "failed" and entry.get("blocked") is True, (
                        f"{name}: expected blocked failure, got {entry}"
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
                    if expected in {"done", "blocked"}:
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
                            f"{name}: failed/unverified queue task must stay queued: ids={ids}"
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
            evidence.append("probe blocked-queue: PASS (queue entry deleted on BLOCKED)")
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


def check_live_state(
    repo: Path, state_file: Path, goals_dir: Path, jobs_dir: Path
) -> tuple[list[str], list[str]]:
    findings: list[str] = []
    evidence: list[str] = []
    queue_path = repo / QUEUE_REL
    queue_data = load_json(queue_path, None)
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
            if status in TERMINAL_STATUSES or status == "running":
                findings.append(
                    f"consumed goal/trigger file remains in watched directory: "
                    f"file={entry_path.name} task={task_id} state_status={status}"
                )

    jobs_count = 0
    if jobs_dir.is_dir():
        jobs_count = sum(1 for _ in jobs_dir.iterdir())
    evidence.append(
        f"live check: queue_tasks={len(queue_tasks)} state_tasks={len(state_tasks)} "
        f"watched_goal_files={goals_count} jobs={jobs_count}"
    )
    return findings, evidence


def verify(
    repo: Path,
    *,
    state_file: Path,
    goals_dir: Path,
    jobs_dir: Path,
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

    live_findings, live_evidence = check_live_state(repo, state_file, goals_dir, jobs_dir)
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
) -> int:
    result = verify(
        repo,
        state_file=state_file,
        goals_dir=goals_dir,
        jobs_dir=jobs_dir,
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
    if "AGENT_QUEUE_WORKER_SELFTEST_TIMEOUT_SECONDS" not in os.environ:
        assert WORKER_SELFTEST_TIMEOUT_SECONDS >= 600, (
            "default worker selftest timeout is too short under load: "
            f"{WORKER_SELFTEST_TIMEOUT_SECONDS}s"
        )
    script_dir = Path(__file__).resolve().parent
    source = Path(
        os.environ.get(
            "P0_CLEANUP_VERIFIER_AGENT_QUEUE_SOURCE",
            str(script_dir / "agent-queue.py"),
        )
    )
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
        before_alerts = len(received)
        rc = run_verification(
            stale_repo,
            state_file=stale_state,
            goals_dir=stale_goals,
            jobs_dir=pass_jobs,
            audit_file=stale_audit,
            alert_cmd=alert_cmd,
        )
        assert rc != 0, "stale consumed task was not detected"
        assert len(received) == before_alerts + 1, (
            f"stale cleanup sent {len(received) - before_alerts} alerts instead of 1"
        )
        stale_mail = received[-1]["data"]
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
        stale_records = read_jsonl(stale_audit)
        stale_fail = [
            r
            for r in stale_records
            if r.get("event") == "p0_cleanup_verification" and r.get("status") == "fail"
        ]
        assert len(stale_fail) == 1 and stale_fail[0].get("findings"), (
            f"stale audit missing failure: {stale_records!r}"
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

        assert all(
            "operator@selftest.localhost" in item["data"] for item in received
        ), f"test email not addressed to mock operator: {[item['data'] for item in received]!r}"
        print(
            "p0-cleanup-verifier self-test passed: pass path sends no email; "
            "broken cleanup and stale consumed task each trigger exactly one "
            "redacted alert via mock SMTP and write an audit record with evidence; "
            "policy-rejected unconsumed task is exempt"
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
    parser.add_argument("--state", default=str(DEFAULT_STATE_DIR / "state.json"))
    parser.add_argument("--goals-dir", default=str(DEFAULT_GOALS_DIR))
    parser.add_argument("--jobs-dir", default=str(DEFAULT_STATE_DIR / "jobs"))
    parser.add_argument("--audit-file", default=DEFAULT_AUDIT_FILE)
    parser.add_argument("--alert-cmd", default=DEFAULT_ALERT_CMD)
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
    )


if __name__ == "__main__":
    raise SystemExit(main())
