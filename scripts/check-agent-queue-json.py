#!/usr/bin/env python3
"""Validate agent-queue JSON task files before commit/push.

Queue tasks are operator-owned and executed unattended, so a malformed task
must fail at commit time rather than being consumed and rejected by the worker.

Required task schema:
  {
    "id": "unique-lowercase-id",
    "repo": "nixos",
    "priority": "P000" | "P100" | "P200" (P000-P999),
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
import re
import subprocess
import sys
from pathlib import Path

QUEUE_FILES = (
    "agent-queue/queue.json",
    "agent-queue/testing-queue.json",
)
PRIORITY_RE = re.compile(r"^[Pp]\d{3}$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")
TASK_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,119}$")
MAX_RECOMMENDED_CHARS = 3000
REQUIRED = ("id", "repo", "priority", "task", "acceptance")


def fail(path: str, errors: list[str]) -> int:
    print(f"{path}: invalid agent-queue JSON:", file=sys.stderr)
    for error in errors:
        print(f"  - {error}", file=sys.stderr)
    print(
        "\nRequired schema for each task: id, repo, priority (P000-P999: P000-P099 prod/direct-main, "
        "P100-P199 preprod/task-branch, P200-P999 testing/wishlist), "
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
        if isinstance(task_id, str):
            if not TASK_ID_RE.match(task_id):
                errors.append(f"{label}: id must match {TASK_ID_RE.pattern}")
            elif task_id in seen:
                errors.append(f"{label}: duplicate id")
            seen.add(task_id)
        repo = task.get("repo")
        if isinstance(repo, str) and not REPO_RE.match(repo):
            errors.append(f"{label}: repo must match {REPO_RE.pattern}")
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
        task_text = task.get("task")
        acceptance = task.get("acceptance")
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
    args = parser.parse_args(argv)

    paths = args.files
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
    status = 0
    for path in paths:
        try:
            raw = Path(path).read_text(encoding="utf-8")
        except OSError as exc:
            print(f"{path}: cannot read: {exc}", file=sys.stderr)
            status = 1
            continue
        status |= validate(path, raw)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
