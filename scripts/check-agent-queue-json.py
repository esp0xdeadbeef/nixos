#!/usr/bin/env python3
"""Validate agent-queue JSON task files before commit/push.

Queue tasks are operator-owned and executed unattended, so a malformed task
must fail at commit time rather than being consumed and rejected by the worker.

Required task schema:
  {
    "id": "unique-lowercase-id",
    "repo": "nixos",
    "priority": "P000" | "P100" | "P200" (P000-P999),
    "subagents": true | false (required; whether parallel subagent segments are allowed),
    "task": "non-empty task description",
    "acceptance": "non-empty acceptance criteria",
    "branch": "optional non-empty target branch",
    "requester": "optional safe metadata",
    "origin": "optional safe metadata",
    "linked_issue": "optional safe metadata",
    "promoted_from": "optional safe metadata",
    "notify": "optional notify target string or list"
  }

Priority bands: P000-P099 prod/urgent/direct-main; P100-P199 preprod urgent
(preprod/task branch + PR); P200-P999 testing/wishlist (testing branch/queue).

The acceptance field is mandatory: agent-queue.py rejects tasks without it.
Run with --staged to validate staged queue files (used by pre-commit).
"""

from __future__ import annotations

import argparse
import json
import math
import re
import subprocess
import sys
from pathlib import Path

QUEUE_FILES = (
    "agent-queue/queue.json",
    "agent-queue/testing-queue.json",
)
QUEUE_CONFIG = "nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.nix"
QUEUE_MODEL = "deepseek-flash"
ADAPTIVE_LADDER = "off,off,off,low,low,high,max"
FORBIDDEN_MODELS = ("deepseek-v4-pro", "deepseek-pro")
DEFAULT_CONFIG_PATH = Path(__file__).resolve().parents[1] / QUEUE_CONFIG
PRIORITY_RE = re.compile(r"^[Pp]\d{3}$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")
GLOB_PART_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")


def valid_repo_spec(value: str) -> bool:
    """Exact repo name or prefix*suffix glob (e.g. network-*); bare `*`/invalid globs rejected."""
    if REPO_RE.match(value):
        return True
    parts = value.split("*")
    return (
        len(parts) == 2
        and bool(GLOB_PART_RE.match(parts[0]))
        and (not parts[1] or bool(GLOB_PART_RE.match(parts[1])))
    )
TASK_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,119}$")
MAX_RECOMMENDED_CHARS = 3000
REQUIRED = ("id", "repo", "priority", "task", "acceptance")
REQUIRED_BOOL = ("subagents",)


def fail(path: str, errors: list[str]) -> int:
    print(f"{path}: invalid agent-queue JSON:", file=sys.stderr)
    for error in errors:
        print(f"  - {error}", file=sys.stderr)
    print(
        "\nRequired schema for each task: id, repo, priority (P000-P999: P000-P099 prod/direct-main, "
        "P100-P199 preprod/task-branch, P200-P999 testing/wishlist), required boolean subagents, "
        "non-empty task, non-empty acceptance; optional non-empty branch and safe metadata. "
        "Keep task/acceptance concise (acceptance is the testable contract).",
        file=sys.stderr,
    )
    return 1


def validate(path: str, raw: str) -> int:
    errors: list[str] = []
    try:
        data = json.loads(raw)
    except json.JSONDecodeError as exc:
        return fail(path, [f"invalid JSON: {exc}"])

    if not isinstance(data, dict) or not isinstance(data.get("tasks"), list):
        return fail(path, ["top level must be an object with a 'tasks' array"])

    seen: set[str] = set()
    for index, task in enumerate(data["tasks"]):
        label = f"tasks[{index}]"
        if not isinstance(task, dict):
            errors.append(f"{label}: must be an object")
            continue
        task_id = task.get("id")
        if isinstance(task_id, str) and task_id:
            label = f"tasks[{index}] ({task_id})"
        for field in REQUIRED:
            value = task.get(field)
            if not isinstance(value, str) or not value.strip():
                errors.append(f"{label}: missing or empty required field '{field}'")
        for field in REQUIRED_BOOL:
            value = task.get(field)
            if not isinstance(value, bool):
                errors.append(
                    f"{label}: missing or non-boolean required field '{field}' "
                    "(must be explicitly true or false)"
                )
        if isinstance(task_id, str):
            if not TASK_ID_RE.match(task_id):
                errors.append(f"{label}: id must match {TASK_ID_RE.pattern}")
            elif task_id in seen:
                errors.append(f"{label}: duplicate id")
            seen.add(task_id)
        repo = task.get("repo")
        if isinstance(repo, str) and not valid_repo_spec(repo):
            errors.append(
                f"{label}: repo must be an exact name matching {REPO_RE.pattern} "
                "or a valid prefix*suffix glob such as network-* (bare * rejected)"
            )
        acceptance_commands = task.get("acceptance_commands")
        if acceptance_commands is not None:
            if not isinstance(acceptance_commands, list) or not all(
                isinstance(item, str) and item.strip() for item in acceptance_commands
            ):
                errors.append(
                    f"{label}: optional 'acceptance_commands' must be a list of non-empty strings"
                )
        priority = task.get("priority")
        if isinstance(priority, str) and not PRIORITY_RE.match(priority.strip()):
            errors.append(
                f"{label}: priority {priority!r} must match {PRIORITY_RE.pattern} "
                "(P000-P999: P000-P099 prod/direct-main, P100-P199 preprod/task-branch, "
                "P200-P999 testing/wishlist)"
            )
        branch = task.get("branch")
        if branch is not None and (not isinstance(branch, str) or not branch.strip()):
            errors.append(f"{label}: optional branch must be a non-empty string")
        if isinstance(priority, str) and PRIORITY_RE.match(priority.strip()):
            number = int(priority.strip()[1:])
            queue_name = Path(path).name
            if queue_name == "testing-queue.json" and number < 200:
                errors.append(
                    f"{label}: P200-P999 only; {priority!r} belongs in agent-queue/queue.json"
                )
            if queue_name == "queue.json" and number >= 200:
                errors.append(
                    f"{label}: {priority!r} belongs in agent-queue/testing-queue.json, not the main queue"
                )
            target = branch.strip() if isinstance(branch, str) else ""
            if target:
                if 100 <= number < 200 and target in ("main", "refs/heads/main", "testing", "refs/heads/testing"):
                    errors.append(
                        f"{label}: P100-P199 must target a preprod/task branch, not {target!r}"
                    )
                if number >= 200 and target not in ("testing", "refs/heads/testing"):
                    errors.append(
                        f"{label}: P200-P999 may only target the testing branch, not {target!r}"
                    )
                if number < 100 and target in ("testing", "refs/heads/testing"):
                    errors.append(
                        f"{label}: P000-P099 may target main or a task branch, not testing"
                    )
        for field in ("requester", "origin", "linked_issue", "promoted_from"):
            value = task.get(field)
            if value is not None and (not isinstance(value, str) or not value.strip()):
                errors.append(f"{label}: optional metadata '{field}' must be a non-empty string")
        for field in ("notify", "notify_targets"):
            value = task.get(field)
            if value is None:
                continue
            values = [value] if isinstance(value, str) else value
            if not isinstance(values, list) or not all(
                isinstance(item, str) and item.strip() for item in values
            ):
                errors.append(
                    f"{label}: optional metadata '{field}' must be a non-empty string or list of strings"
                )
        push = task.get("push")
        if push is not None and not isinstance(push, bool):
            errors.append(f"{label}: optional push must be a boolean")
        timeout_seconds = task.get("timeout_seconds")
        if timeout_seconds is not None:
            if isinstance(timeout_seconds, bool):
                errors.append(
                    f"{label}: optional timeout_seconds must be a positive number"
                )
            else:
                try:
                    timeout_value = float(timeout_seconds)
                except (TypeError, ValueError):
                    timeout_value = -1.0
                if not math.isfinite(timeout_value) or timeout_value <= 0:
                    errors.append(
                        f"{label}: optional timeout_seconds must be a positive number"
                    )
        for field in ("verify_hosts", "verify_units"):
            value = task.get(field)
            if value is None:
                continue
            values = [value] if isinstance(value, str) else value
            if not isinstance(values, list) or not all(
                isinstance(item, str) and item.strip() for item in values
            ):
                errors.append(
                    f"{label}: optional '{field}' must be a non-empty string or list of strings"
                )
        task_text = task.get("task")
        acceptance = task.get("acceptance")
        if isinstance(task_text, str) and isinstance(acceptance, str):
            compact_task = "".join(task_text.split())
            compact_acceptance = "".join(acceptance.split())
            if len(compact_task) < 8:
                errors.append(f"{label}: task text is trivial or too short")
            if len(compact_acceptance) < 8:
                errors.append(f"{label}: acceptance text is trivial or too short")
            if len(compact_task) + len(compact_acceptance) < 20:
                errors.append(f"{label}: task and acceptance together are too short")
        if isinstance(task_text, str) and len(task_text) > MAX_RECOMMENDED_CHARS:
            print(
                f"{path}: warning: {label} task is {len(task_text)} chars "
                f"(> {MAX_RECOMMENDED_CHARS}); move runbook detail to docs and keep "
                "the task/acceptance contract concise",
                file=sys.stderr,
            )
        if isinstance(acceptance, str) and len(acceptance) > MAX_RECOMMENDED_CHARS:
            print(
                f"{path}: warning: {label} acceptance is {len(acceptance)} chars "
                f"(> {MAX_RECOMMENDED_CHARS}); keep acceptance testable and concise",
                file=sys.stderr,
            )

    if errors:
        return fail(path, errors)
    print(f"{path}: agent-queue JSON ok ({len(data['tasks'])} task(s))")
    return 0


def validate_config(raw: str, path: str = QUEUE_CONFIG, *, quiet: bool = False) -> int:
    """Assert the queue Nix config keeps the flash model, adaptive ladder and
    python bytecode hygiene, and never selects a legacy pro model."""
    errors: list[str] = []
    assignments = dict(
        re.findall(
            r'^\s*([A-Z][A-Z0-9_]+)\s*=\s*"([^"]*)";', raw, re.MULTILINE
        )
    )
    if assignments.get("AGENT_QUEUE_MODEL") != QUEUE_MODEL:
        errors.append(
            f"AGENT_QUEUE_MODEL must be {QUEUE_MODEL!r}, "
            f"got {assignments.get('AGENT_QUEUE_MODEL')!r}"
        )
    if assignments.get("AGENT_QUEUE_THINKING_LADDER") != ADAPTIVE_LADDER:
        errors.append(
            f"AGENT_QUEUE_THINKING_LADDER must be {ADAPTIVE_LADDER!r}, "
            f"got {assignments.get('AGENT_QUEUE_THINKING_LADDER')!r}"
        )
    if assignments.get("PYTHONPYCACHEPREFIX") != "/dev/shm":
        errors.append(
            "PYTHONPYCACHEPREFIX must be '/dev/shm', "
            f"got {assignments.get('PYTHONPYCACHEPREFIX')!r}"
        )
    for line_no, line in enumerate(raw.splitlines(), start=1):
        code = line.split("#", 1)[0]
        for model in FORBIDDEN_MODELS:
            if re.search(rf'"{re.escape(model)}', code):
                errors.append(
                    f"line {line_no}: forbidden model setting {model!r} in queue config"
                )
    if errors:
        if not quiet:
            print(f"{path}: invalid agent-queue config:", file=sys.stderr)
            for error in errors:
                print(f"  - {error}", file=sys.stderr)
        return 1
    if not quiet:
        print(f"{path}: agent-queue config ok ({QUEUE_MODEL}, adaptive ladder, /dev/shm pycache)")
    return 0


def selftest_config(config_path: Path | None = None) -> int:
    """Prove the checker rejects any deepseek-v4-pro/deepseek-pro queue model."""
    path = config_path or DEFAULT_CONFIG_PATH
    raw = path.read_text(encoding="utf-8")
    status = validate_config(raw, str(path))
    for bad_model in FORBIDDEN_MODELS:
        tampered = re.sub(
            r'AGENT_QUEUE_MODEL\s*=\s*"[^"]*"',
            f'AGENT_QUEUE_MODEL = "{bad_model}"',
            raw,
        )
        assert tampered != raw, "config has no AGENT_QUEUE_MODEL assignment"
        if validate_config(tampered, f"selftest({bad_model})", quiet=True) == 0:
            print(
                f"selftest: checker accepted forbidden model {bad_model!r}",
                file=sys.stderr,
            )
            return 1
        extra = raw + f'\nAGENT_QUEUE_MODEL = "{bad_model}";\n'
        if validate_config(extra, f"selftest-extra({bad_model})", quiet=True) == 0:
            print(
                f"selftest: checker accepted extra forbidden model setting {bad_model!r}",
                file=sys.stderr,
            )
            return 1
    return status


def read_staged(path: str) -> str | None:
    result = subprocess.run(
        ["git", "show", f":{path}"],
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode != 0:
        return None
    return result.stdout


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", nargs="*", help="queue JSON files to validate")
    parser.add_argument(
        "--staged",
        action="store_true",
        help="validate staged versions of known queue files (pre-commit mode)",
    )
    parser.add_argument(
        "--config",
        action="store_true",
        help="validate the agent-queue Nix config (model/ladder/pycache policy)",
    )
    parser.add_argument(
        "--config-selftest",
        action="store_true",
        help="prove the config checker rejects deepseek-v4-pro/deepseek-pro",
    )
    args = parser.parse_args(argv)

    if args.config_selftest:
        return selftest_config(Path(args.files[0]) if args.files else None)

    paths = args.files
    status = 0
    if args.config:
        config_path = Path(paths[0]) if paths else DEFAULT_CONFIG_PATH
        try:
            raw_config = config_path.read_text(encoding="utf-8")
        except OSError as exc:
            print(f"{config_path}: cannot read: {exc}", file=sys.stderr)
            return 1
        status |= validate_config(raw_config, str(config_path))
        paths = paths[1:]
        if not paths:
            return status
    if args.staged:
        staged = subprocess.run(
            ["git", "diff", "--cached", "--name-only", "--", *QUEUE_FILES],
            text=True,
            capture_output=True,
            check=True,
        ).stdout.splitlines()
        paths = [path for path in QUEUE_FILES if path in staged]
        if not paths:
            return 0
        status = 0
        for path in paths:
            raw = read_staged(path)
            if raw is None:
                continue
            status |= validate(path, raw)
        return status

    if not paths:
        paths = [path for path in QUEUE_FILES if Path(path).is_file()]
    for path in paths:
        try:
            raw = Path(path).read_text(encoding="utf-8")
        except OSError as exc:
            print(f"{path}: cannot read: {exc}", file=sys.stderr)
            status = 1
            continue
        status |= validate(path, raw)
    # Default run also guards the queue config: model, adaptive ladder,
    # PYTHONPYCACHEPREFIX, and rejection of any pro model setting.
    if not args.files:
        status |= validate_config(DEFAULT_CONFIG_PATH.read_text(encoding="utf-8"))
        if status == 0:
            status |= selftest_config(DEFAULT_CONFIG_PATH)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
