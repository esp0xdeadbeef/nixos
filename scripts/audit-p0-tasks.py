#!/usr/bin/env python3
"""Audit P0 tasks for pushed commit evidence, acceptance evidence, and goal specs.

Covers every P0 task visible in the queue, the worker state ledger, and git
history. Tasks that predate the goal-file/RPC runner are reported with an
explicit gap instead of inventing a spec hash or rewriting queue/history records.

Read-only: never edits the queue file or git history.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

TASK_ID_RE = re.compile(r"\bp0-[a-z0-9][a-z0-9-]*\b")
URL_RE = re.compile(r"\b[A-Za-z][A-Za-z0-9+.-]*://[^\s'\"<>]+")
GOAL_SELFTEST = "goal-selftest"
AGENT_QUEUE_REL = "nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py"


def git(repo: Path, args: list[str], *, check: bool = False, timeout: int = 30) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        text=True,
        capture_output=True,
        check=check,
        timeout=timeout,
    )


def sanitize(text: str) -> str:
    return " ".join(URL_RE.sub("<url>", str(text)).split())[:300]


def load_queue(path: Path) -> list[dict]:
    if not path.is_file():
        return []
    data = json.loads(path.read_text(encoding="utf-8"))
    tasks = data.get("tasks", []) if isinstance(data, dict) else data
    if not isinstance(tasks, list):
        return []
    return [t for t in tasks if isinstance(t, dict)]


def load_state(path: Path | None) -> dict:
    if path is None or not path.is_file():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return {}
    tasks = data.get("tasks", {}) if isinstance(data, dict) else {}
    return tasks if isinstance(tasks, dict) else {}


def queue_history_task_ids(repo: Path) -> set[str]:
    """Return task IDs that ever appeared in a committed queue file."""
    proc = git(
        repo,
        [
            "log",
            "--all",
            "-p",
            "--",
            "agent-queue/queue.json",
            "agent-queue/testing-queue.json",
        ],
        timeout=120,
    )
    ids: set[str] = set()
    if proc.returncode != 0:
        return ids
    for line in proc.stdout.splitlines():
        match = re.match(r'^\+\s*"id":\s*"([^"]+)"', line)
        if match and TASK_ID_RE.fullmatch(match.group(1)):
            ids.add(match.group(1))
    return ids


def history_task_ids(
    repo: Path, allowed_ids: set[str] | None = None
) -> dict[str, list[str]]:
    proc = git(repo, ["log", "--all", "--format=%H%x00%B%x01"])
    out: dict[str, list[str]] = {}
    if proc.returncode != 0:
        return out
    for record in proc.stdout.split("\x01"):
        if "\x00" not in record:
            continue
        commit, body = record.split("\x00", 1)
        commit = commit.strip()
        if not commit:
            continue
        subject = body.strip().splitlines()[0].strip() if body.strip() else ""
        if re.match(r"^chore\(agent-queue\): (?:consume|requeue|restore)\b", subject):
            continue
        for task_id in sorted(set(TASK_ID_RE.findall(body))):
            if allowed_ids is not None and task_id not in allowed_ids:
                continue
            out.setdefault(task_id, [])
            if commit not in out[task_id]:
                out[task_id].append(commit)
    return out


def commit_exists(repo: Path, commit: str) -> bool:
    if not commit:
        return False
    return git(repo, ["cat-file", "-e", f"{commit}^{{commit}}"]).returncode == 0


def is_ancestor(repo: Path, commit: str, ref: str) -> bool:
    if not commit_exists(repo, commit):
        return False
    if git(repo, ["rev-parse", "--verify", ref]).returncode != 0:
        return False
    return git(repo, ["merge-base", "--is-ancestor", commit, ref]).returncode == 0


def commit_subject(repo: Path, commit: str) -> str:
    proc = git(repo, ["show", "-s", "--format=%s", commit])
    return sanitize(proc.stdout.strip()) if proc.returncode == 0 else ""


def commit_body(repo: Path, commit: str) -> str:
    proc = git(repo, ["show", "-s", "--format=%B", commit])
    return proc.stdout if proc.returncode == 0 else ""


def remote_main_tip(repo: Path) -> str | None:
    if git(repo, ["remote", "get-url", "origin"]).returncode != 0:
        return None
    try:
        proc = git(repo, ["ls-remote", "origin", "refs/heads/main"], timeout=15)
    except subprocess.TimeoutExpired:
        return None
    if proc.returncode != 0:
        return None
    first = proc.stdout.strip().splitlines()
    return first[0].split()[0] if first else None


def remote_contains(repo: Path, commit: str, remote_tip: str | None, main_ref: str) -> tuple[bool, str]:
    if not remote_tip:
        return False, "remote main tip unavailable"
    if not commit_exists(repo, commit):
        return False, "commit object not present"
    if remote_tip == git(repo, ["rev-parse", main_ref]).stdout.strip():
        return is_ancestor(repo, commit, main_ref), f"remote main == {main_ref}"
    if commit_exists(repo, remote_tip):
        return is_ancestor(repo, commit, remote_tip), f"remote main {remote_tip[:12]}"
    # Fetch the remote tip if it is a newer commit than the local ref.
    fetch = git(repo, ["fetch", "--quiet", "origin", "refs/heads/main:refs/remotes/origin/audit-main"], timeout=30)
    if fetch.returncode == 0 and is_ancestor(repo, commit, "refs/remotes/origin/audit-main"):
        return True, "fetched remote main"
    return False, "remote main does not contain commit"


def _strip_allowed_texts(text: str, allowed_texts: list[str]) -> str:
    for allowed in sorted(allowed_texts, key=len, reverse=True):
        if allowed:
            text = text.replace(allowed, "")
    return text


def goal_file_check(path: Path, task: dict) -> tuple[bool, str]:
    if not path.is_file():
        return False, f"goal file missing: {path}"
    text = path.read_text(encoding="utf-8")
    digest = hashlib.sha256(text.encode("utf-8")).hexdigest()
    task_text = str(task.get("task") or "")
    acceptance = str(task.get("acceptance") or "")
    if task_text and task_text not in text:
        return False, "goal file does not contain immutable task text"
    if acceptance and acceptance not in text:
        return False, "goal file does not contain immutable acceptance text"
    # The immutable task/acceptance text may legitimately mention URLs or
    # config keys like initialClusterToken=; only reject extra URL/credential
    # material added around that immutable text. Historical goals whose queue
    # entry is already consumed still carry the sections inside goal.md.
    allowed_texts = [task_text, acceptance]
    section = re.search(
        r"## Task \(immutable\)\n(.*?)\n\n## Acceptance \(immutable\)\n"
        r"(.*?)(?:\n\n## Execution rules \(immutable\)|\Z)",
        text,
        re.DOTALL,
    )
    if section:
        allowed_texts.extend([section.group(1), section.group(2)])
    scanned = _strip_allowed_texts(text, allowed_texts)
    if "://" in scanned or re.search(
        r"(?i)(psk|token|password|secret)\s*[:=]", scanned
    ):
        return False, "goal file contains URL or credential-like material"
    return True, f"{path} sha256={digest}"


def mandatory_p0_docs(repo: Path) -> list[str]:
    source = repo / AGENT_QUEUE_REL
    if not source.is_file():
        return []
    text = source.read_text(encoding="utf-8")
    match = re.search(r"P0_MANDATORY_DOCS\s*=\s*\((.*?)\)", text, re.DOTALL)
    if not match:
        return []
    return re.findall(r'"([^"]+)"', match.group(1))


DOC_ALIASES = {
    # docs/p0-breakglass.md is the retained symlink alias for the renamed doc;
    # snapshots captured before the rename are still a valid mandatory-doc run.
    "docs/p0xx-breakglass.md": ("docs/p0-breakglass.md",),
}


def context_snapshot_check(path: Path, required_docs: list[str]) -> tuple[bool, str]:
    if not path.is_file():
        return False, f"context snapshot missing: {path}"
    text = path.read_text(encoding="utf-8")
    if not required_docs:
        return False, "mandatory P0 doc list not found in worker source"
    missing = []
    for rel in required_docs:
        names = (rel, *DOC_ALIASES.get(rel, ()))
        if not any(
            f"BEGIN MANDATORY P0 DOC {name} " in text
            and f"END MANDATORY P0 DOC {name} " in text
            for name in names
        ):
            missing.append(rel)
    if missing:
        return False, "context snapshot missing docs: " + ", ".join(missing)
    if "://" in text or re.search(r"(?i)(psk|token|password|secret)\s*[:=]", text):
        return False, "context snapshot contains URL or credential-like material"
    return True, f"{path} docs={','.join(required_docs)}"


DOC_BLOCK_RE = re.compile(
    r"^===== BEGIN MANDATORY P0 DOC (?P<rel>\S+)"
    r"(?: sha256=(?P<sha>[0-9a-f]{64}))? =====\n"
    r"(?P<body>.*?)^===== END MANDATORY P0 DOC (?P=rel) =====(?:\n|$)",
    re.MULTILINE | re.DOTALL,
)


def context_docs_match(
    text: str, manifest: object
) -> list[str]:
    """Return manifest doc paths whose snapshot content/hash/bytes disagree."""
    if not isinstance(manifest, list):
        return []
    blocks = list(DOC_BLOCK_RE.finditer(text))
    mismatched: list[str] = []
    for item in manifest:
        if not isinstance(item, dict):
            mismatched.append("<invalid-manifest-entry>")
            continue
        rel = str(item.get("path") or "")
        expected_sha = str(item.get("sha256") or "")
        expected_bytes = item.get("bytes")
        if not rel or not expected_sha:
            mismatched.append(rel or "<invalid-manifest-entry>")
            continue
        names = (rel, *DOC_ALIASES.get(rel, ()))
        matched = False
        for block in blocks:
            if block.group("rel") not in names:
                continue
            marker_sha = block.group("sha")
            if marker_sha and marker_sha != expected_sha:
                continue
            body = block.group("body")
            candidates = [body]
            # The worker appends a newline separator only when the source doc
            # did not already end with one; accept either exact variant.
            if body.endswith("\n"):
                candidates.append(body[:-1])
            for candidate in candidates:
                raw = candidate.encode("utf-8")
                if hashlib.sha256(raw).hexdigest() != expected_sha:
                    continue
                if expected_bytes is not None and len(raw) != expected_bytes:
                    continue
                matched = True
                break
            if matched:
                break
        if not matched:
            mismatched.append(rel)
    return mismatched


def recorded_spec_check(
    goal_path: Path | None,
    context_path: Path | None,
    entry: dict,
) -> tuple[bool, str]:
    """Verify audit inputs still match the worker-recorded spec/manifest hashes."""
    if not isinstance(entry, dict):
        return True, ""
    checked: list[str] = []
    spec_hash = entry.get("spec_hash")
    if isinstance(spec_hash, str) and spec_hash:
        if (
            goal_path is None
            or context_path is None
            or not goal_path.is_file()
            or not context_path.is_file()
        ):
            return False, "recorded spec_hash present but goal/context file missing"
        goal_text = goal_path.read_text(encoding="utf-8")
        context_text = context_path.read_text(encoding="utf-8")
        calculated = hashlib.sha256(
            (goal_text + context_text).encode("utf-8")
        ).hexdigest()
        if calculated != spec_hash:
            return False, (
                "goal/context sha256 does not match recorded spec_hash "
                f"({calculated[:12]} != {spec_hash[:12]})"
            )
        checked.append("spec_hash")
    manifest = entry.get("context_docs")
    if isinstance(manifest, list) and manifest:
        if context_path is None or not context_path.is_file():
            return False, "recorded context_docs present but context file missing"
        mismatched = context_docs_match(
            context_path.read_text(encoding="utf-8"), manifest
        )
        if mismatched:
            return False, (
                "context snapshot does not match recorded context_docs: "
                + ", ".join(mismatched)
            )
        checked.append("context_docs")
    if checked:
        return True, ", ".join(checked) + " match recorded worker state"
    return True, ""


def rpc_path_check(repo: Path, commit: str) -> tuple[bool, str]:
    source_path = AGENT_QUEUE_REL
    proc = git(repo, ["show", f"{commit}:{source_path}"])
    if proc.returncode != 0:
        return False, "agent-queue.py not present at commit"
    text = proc.stdout
    required = [
        '"--mode"',
        '"rpc"',
        '"/goal @',
        "@{context_file}",
        "P0_MANDATORY_DOCS",
        "write_p0_context",
        "p0-context.md",
        "spec_hash",
        "verify_remote_branch_contains",
        "claim_trigger_file",
        "remove_queue_task_from_file",
    ]
    missing = [token for token in required if token not in text]
    if missing:
        return False, "missing RPC/goal/context/push markers: " + ", ".join(missing)
    return True, "pi --mode rpc + /goal @<goal> @<context> + mandatory doc context + spec hash + push verification present"


def _worker_log_has_done(log_path: Path) -> bool:
    text = log_path.read_text(encoding="utf-8", errors="replace")
    return bool(re.search(r"\] task done(?: commit=| spec=|$)", text, re.MULTILINE))


def worker_log_done_evidence(
    log_path: Path,
    task_id: str,
    expected_commit: str | None = None,
    repo: Path | None = None,
) -> tuple[bool, str]:
    """Require this task's worker.log with a matching final task-done marker."""
    text = log_path.read_text(encoding="utf-8", errors="replace")
    starts = list(
        re.finditer(
            rf"(?:^|\] )starting task {re.escape(task_id)}(?:\s|$)",
            text,
            re.MULTILINE,
        )
    )
    if not starts:
        return False, f"worker.log does not record starting task {task_id}: {log_path}"
    # Only the final run in this log counts: an earlier successful run must
    # not hide a later restart/attempt that never recorded task done.
    tail = text[starts[-1].start():]
    done_matches = list(
        re.finditer(
            r"^\[[^\n]+\] task done(?:\s+commit=([0-9a-fA-F]{7,40}))?(?:\s|$)",
            tail,
            re.MULTILINE,
        )
    )
    if not done_matches:
        return False, (
            f"worker.log has no task-done marker despite status=done: {log_path}"
        )
    terminal = list(
        re.finditer(
            r"^\[[^\n]+\] task (done|failed|blocked)(?:[\s:]|$)",
            tail,
            re.MULTILINE,
        )
    )
    if not terminal or terminal[-1].group(1) != "done":
        return False, (
            f"worker.log ends in a non-done task marker despite status=done: {log_path}"
        )
    # Use the final task-done marker, not any earlier matching one: a log
    # that later records a different/no commit must not pass acceptance, and
    # a commitless done marker is never sufficient acceptance evidence.
    final_marker = done_matches[-1]
    marker_commit = final_marker.group(1)
    if not marker_commit:
        return False, f"worker.log task-done marker has no commit: {log_path}"
    if repo is not None and not commit_exists(repo, marker_commit):
        return False, (
            f"worker.log task-done commit {marker_commit[:12]} is not present "
            f"in this checkout: {log_path}"
        )
    if expected_commit and not (
        expected_commit.startswith(marker_commit)
        or marker_commit.startswith(expected_commit)
    ):
        return False, (
            f"worker.log task-done commit does not match recorded commit "
            f"{expected_commit[:12]}: {log_path}"
        )
    return True, f"recorded in {log_path} (task done)"


def acceptance_evidence(
    task_id: str,
    entry: dict,
    jobs_dir: Path | None,
    explicit: Path | None,
    commit: str | None,
    repo: Path,
) -> tuple[bool, str]:
    status = str(entry.get("status") or "absent")
    if status != "done":
        return False, (
            f"task status={status}; acceptance not verified "
            "(only done tasks with recorded evidence pass)"
        )
    expected_commit = commit or entry.get("commit")
    expected_commit = str(expected_commit) if expected_commit else None
    job_dir_value = entry.get("job_dir")
    if job_dir_value:
        log_path = Path(job_dir_value) / "worker.log"
        if not log_path.is_file():
            return False, (
                f"worker.log missing despite status=done: {log_path}"
            )
        ok, note = worker_log_done_evidence(log_path, task_id, expected_commit, repo)
        return ok, note
    if jobs_dir is not None and jobs_dir.is_dir():
        candidates = sorted(jobs_dir.glob(f"{task_id}-*"), reverse=True)
        checked_logs: list[Path] = []
        last_note = ""
        for candidate in candidates:
            suffix = candidate.name[len(task_id) + 1 :] if candidate.name.startswith(task_id + "-") else ""
            if not suffix.isdigit():
                continue
            log_path = candidate / "worker.log"
            if not log_path.is_file():
                continue
            checked_logs.append(log_path)
            ok, note = worker_log_done_evidence(log_path, task_id, expected_commit, repo)
            if ok:
                return True, note
            last_note = note
        if checked_logs:
            return False, last_note
    # An explicit evidence file or a commit-message mention is not proof that
    # the worker completed the task; require a recorded task-done worker marker.
    return False, "no recorded task-done acceptance evidence found"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=".")
    parser.add_argument("--queue", default="agent-queue/queue.json")
    parser.add_argument("--state", default="/persist/agent-queue/state.json")
    parser.add_argument("--jobs-dir", default="/persist/agent-queue/jobs")
    parser.add_argument("--task-id", default="", help="current task id to audit explicitly")
    parser.add_argument("--current-commit", default="", help="commit for the current task")
    parser.add_argument("--goal-file", default="", help="goal spec file for the current task")
    parser.add_argument("--context-file", default="", help="mandatory P0 doc context snapshot for the current task")
    parser.add_argument("--acceptance-evidence", default="", help="recorded acceptance output file for the current task")
    parser.add_argument("--main-ref", default="main")
    parser.add_argument("--strict", action="store_true", help="exit 1 if any task has a gap")
    parser.add_argument("--report", default="", help="write the report to this file outside the repo")
    args = parser.parse_args(argv)

    repo = Path(args.repo).resolve()
    queue_path = Path(args.queue)
    if not queue_path.is_absolute():
        queue_path = repo / queue_path
    queue = load_queue(queue_path)
    queue_by_id = {
        str(t.get("id")): t for t in queue if t.get("id")
    }
    state_path = Path(args.state) if args.state else None
    state = load_state(state_path)
    jobs_dir = Path(args.jobs_dir) if args.jobs_dir else None

    task_ids: list[str] = []
    for task in queue:
        tid = str(task.get("id") or "")
        priority = str(task.get("priority") or "")
        in_p000_band = (
            len(priority) == 4
            and priority[0] in "Pp"
            and priority[1:].isdigit()
            and int(priority[1:]) < 100
        )
        if tid and (in_p000_band or tid.startswith("p0-")):
            if tid not in task_ids:
                task_ids.append(tid)
    for tid in state:
        if tid.startswith("p0-") and tid not in task_ids:
            task_ids.append(tid)
    current_task_id = args.task_id.strip()
    if current_task_id and current_task_id not in task_ids:
        task_ids.append(current_task_id)
    allowed_history_ids = set(queue_by_id) | set(queue_history_task_ids(repo))
    allowed_history_ids.update(
        tid for tid in state if isinstance(tid, str) and tid.startswith("p0-")
    )
    history = history_task_ids(repo, allowed_history_ids)
    for tid in history:
        if tid not in task_ids:
            task_ids.append(tid)

    main_tip = git(repo, ["rev-parse", "--verify", args.main_ref]).stdout.strip()
    remote_tip = remote_main_tip(repo)
    explicit_acceptance = Path(args.acceptance_evidence) if args.acceptance_evidence else None
    goal_file = Path(args.goal_file) if args.goal_file else None
    context_file = Path(args.context_file) if args.context_file else None
    required_context_docs = mandatory_p0_docs(repo)

    lines: list[str] = []
    gaps = 0
    failures = 0

    def emit(line: str = "") -> None:
        lines.append(line)
        print(line)

    emit(f"P0 verification audit: repo={repo} main={args.main_ref}@{main_tip[:12] or 'missing'}")
    if remote_tip:
        emit(f"remote main tip: {remote_tip[:12]}")
    else:
        emit("remote main tip: GAP (not verified)")
    emit("")

    for tid in task_ids:
        queue_task = queue_by_id.get(tid, {})
        entry = state.get(tid, {}) if isinstance(state.get(tid), dict) else {}
        candidates: list[str] = []
        if tid == current_task_id and args.current_commit:
            candidates.append(args.current_commit)
        if entry.get("commit"):
            candidates.append(str(entry["commit"]))
        for c in history.get(tid, []):
            if c not in candidates:
                candidates.append(c)

        chosen = None
        for candidate in candidates:
            if commit_exists(repo, candidate):
                chosen = candidate
                break
        if chosen is None and candidates:
            chosen = candidates[0]

        emit(f"TASK {tid}")
        task_gap = False
        task_fail = False
        if not chosen:
            emit("  commit: GAP no pushed commit evidence found")
            task_gap = True
        elif not commit_exists(repo, chosen):
            emit(f"  commit: GAP recorded {chosen[:12]} is not present in this checkout")
            task_gap = True
        else:
            subject = commit_subject(repo, chosen)
            on_main = is_ancestor(repo, chosen, args.main_ref)
            emit(f"  commit: {chosen} {subject}".rstrip())
            if on_main:
                emit(f"  main: PASS commit is on {args.main_ref}")
            else:
                emit(f"  main: GAP commit is not on {args.main_ref}")
                task_gap = True
        if chosen and commit_exists(repo, chosen):
            remote_ok, remote_note = remote_contains(repo, chosen, remote_tip, args.main_ref)
            if remote_ok:
                emit(f"  remote: PASS pushed commit is on remote main ({remote_note})")
            else:
                emit(f"  remote: GAP {remote_note}")
                task_gap = True

        acc_ok, acc_note = acceptance_evidence(
            tid,
            entry,
            jobs_dir,
            explicit_acceptance if tid == current_task_id else None,
            chosen,
            repo,
        )
        if acc_ok:
            emit(f"  acceptance: PASS {acc_note}")
        else:
            emit(f"  acceptance: GAP {acc_note}")
            task_gap = True

        # Goal spec: current task may have an explicit goal file; future tasks
        # have job_dir/goal.md. Older tasks predating goal files record a gap.
        candidate_goal = None
        if tid == current_task_id and goal_file is not None:
            candidate_goal = goal_file
        elif entry.get("goal_file"):
            candidate_goal = Path(str(entry["goal_file"]))
        elif entry.get("job_dir") and (Path(str(entry["job_dir"])) / "goal.md").is_file():
            candidate_goal = Path(str(entry["job_dir"])) / "goal.md"
        candidate_context = None
        if tid == current_task_id and context_file is not None:
            candidate_context = context_file
        elif entry.get("context_file"):
            candidate_context = Path(str(entry["context_file"]))
        elif entry.get("job_dir") and (Path(str(entry["job_dir"])) / "p0-context.md").is_file():
            candidate_context = Path(str(entry["job_dir"])) / "p0-context.md"
        if candidate_goal is not None:
            spec_ok, spec_note = goal_file_check(candidate_goal, queue_task or {})
            if not spec_ok and spec_note == "goal file does not contain immutable task text":
                # A queued failed/blocked task may be edited by the operator
                # after the run was snapshotted. Only accept the historical
                # snapshot when a recorded spec_hash/context manifest proves
                # it is the goal the worker actually ran.
                snapshot_ok, snapshot_note = recorded_spec_check(
                    candidate_goal, candidate_context, entry
                )
                if snapshot_ok and snapshot_note:
                    spec_ok, spec_note = goal_file_check(candidate_goal, {})
                    if spec_ok:
                        spec_note += " (queue task updated after recorded snapshot)"
            if spec_ok:
                emit(f"  goal-spec: PASS {spec_note}")
            else:
                emit(f"  goal-spec: FAIL {spec_note}")
                task_fail = True
        else:
            emit(
                "  goal-spec: GAP task predates goal-file/RPC runner; "
                "no goal file or verified spec hash recorded (not fabricated)"
            )
            task_gap = True

        if candidate_context is not None:
            ctx_ok, ctx_note = context_snapshot_check(candidate_context, required_context_docs)
            if ctx_ok:
                emit(f"  p0-context: PASS {ctx_note}")
            else:
                emit(f"  p0-context: FAIL {ctx_note}")
                task_fail = True
        else:
            emit(
                "  p0-context: GAP task predates mandatory P0 doc context snapshot; "
                "no per-run p0-context.md recorded (not rewritten)"
            )
            task_gap = True

        binding_ok, binding_note = recorded_spec_check(
            candidate_goal, candidate_context, entry
        )
        if binding_note:
            if binding_ok:
                emit(f"  spec-binding: PASS {binding_note}")
            else:
                emit(f"  spec-binding: FAIL {binding_note}")
                task_fail = True

        if tid == current_task_id and chosen and commit_exists(repo, chosen):
            rpc_ok, rpc_note = rpc_path_check(repo, chosen)
            if rpc_ok:
                emit(f"  rpc-path: PASS {rpc_note}")
            else:
                emit(f"  rpc-path: FAIL {rpc_note}")
                task_fail = True

        if task_fail:
            failures += 1
        elif task_gap:
            gaps += 1
        emit("")

    emit(
        f"summary: tasks={len(task_ids)} gaps={gaps} failures={failures}"
    )
    if args.report:
        report_path = Path(args.report)
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    if failures or (args.strict and gaps):
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
