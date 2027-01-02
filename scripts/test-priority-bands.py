#!/usr/bin/env python3
"""Hermetic checks for canonical P000-P999 priority bands, queues and docs examples."""

from __future__ import annotations

import importlib.util
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load_module(name: str, rel: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def main() -> int:
    worker = load_module(
        "agent_queue_worker",
        "nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py",
    )
    checker = load_module("agent_queue_checker", "scripts/check-agent-queue-json.py")

    # Band classification and ordering: P000-P099, P100-P199, P200-P999.
    assert worker.priority_band(0) == "P000-P099"
    assert worker.priority_band(99) == "P000-P099"
    assert worker.priority_band(100) == "P100-P199"
    assert worker.priority_band(199) == "P100-P199"
    assert worker.priority_band(200) == "P200-P999"
    assert worker.priority_band(999) == "P200-P999"
    band_tasks = [
        {"id": "p2", "priority": "P200"},
        {"id": "p1", "priority": "P100"},
        {"id": "p0-a", "priority": "P099"},
        {"id": "p0-b", "priority": "P000"},
        {"id": "p1-b", "priority": "P199"},
    ]
    # Strict numeric PXXX ascending, independent of queue-file order; equal
    # priorities keep their original (stable FIFO) relative order.
    assert [t["id"] for t in worker.order_queue_tasks(band_tasks)] == [
        "p0-b", "p0-a", "p1", "p1-b", "p2"
    ], "band/numeric ordering wrong"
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
    for permutation in (mixed, list(reversed(mixed))):
        assert [t["priority"] for t in worker.order_queue_tasks(permutation)] == [
            "P000", "P001", "P004", "P009", "P100", "P199", "P200", "P999"
        ], "strict numeric PXXX ordering wrong"
    assert [t["priority"] for t in worker.order_queue_tasks([
        {"id": "200", "priority": "P200"},
        {"id": "100", "priority": "P100"},
        {"id": "199", "priority": "P199"},
        {"id": "099", "priority": "P099"},
    ])] == ["P099", "P100", "P199", "P200"], "boundary order wrong"
    ties = [
        {"id": "tie-a", "priority": "P100"},
        {"id": "tie-b", "priority": "P100"},
        {"id": "tie-c", "priority": "P100"},
    ]
    assert [t["id"] for t in worker.order_queue_tasks(ties)] == [
        "tie-a", "tie-b", "tie-c"
    ], "equal-priority tie-break not stable FIFO"

    # Push-policy boundaries and routing defaults.
    assert worker.validate_task_push_policy({"priority": "P099"}) == ("P099", "main")
    assert worker.validate_task_push_policy({"priority": "P100", "id": "x"}) == (
        "P100", "preprod/x"
    )
    assert worker.validate_task_push_policy({"priority": "P199", "id": "x"}) == (
        "P199", "preprod/x"
    )
    assert worker.validate_task_push_policy({"priority": "P200"}) == ("P200", "testing")
    assert worker.validate_task_push_policy({"priority": "P999"}) == ("P999", "testing")
    for value in ("P100", "P199", "P200", "P999"):
        try:
            worker.validate_task_push_policy({"priority": value, "branch": "main"})
            raise AssertionError(f"direct-main allowed for {value}")
        except worker.PushPolicyError:
            pass
    for bad in ("P0", "P1", "P2", "P3", "P99", "P1000"):
        try:
            worker.parse_task_priority({"priority": bad})
            raise AssertionError(f"malformed priority allowed: {bad}")
        except worker.PushPolicyError:
            pass

    # The commit gate rejects legacy priorities, wrong-band branches and bad metadata.
    base = {
        "id": "example-task",
        "repo": "nixos",
        "subagents": False,
        "task": "Do something useful.",
        "acceptance": "Show the check output.",
    }
    def checker_rc(task: dict) -> int:
        return checker.validate("negative-example", json.dumps({"tasks": [task]}))

    assert checker_rc(dict(base, priority="P999", branch="testing")) == 0
    assert checker_rc(dict(
        base,
        priority="P100",
        branch="preprod/example-task",
        requester="operator",
        origin="mail-lane",
        linked_issue="issue-1",
        promoted_from="p200-source",
        notify=["operator", "p000-queue"],
    )) == 0
    for bad in (
        dict(base, priority="P0"),
        {k: v for k, v in base.items() if k != "subagents"} | {"priority": "P000"},
        dict(base, priority="P000", subagents="false"),
        dict(base, priority="P000", subagents=None),
        dict(base, priority="P100", branch="main"),
        dict(base, priority="P199", branch="testing"),
        dict(base, priority="P200", branch="agent/p2"),
        dict(base, priority="P999", branch="main"),
        dict(base, priority="P999", branch="testing", notify=[""]),
        dict(base, priority="P100", branch="preprod/x", linked_issue=7),
        dict(base, priority="P000", task="short"),
        dict(base, priority="P000", acceptance="ok"),
        dict(base, priority="P000", timeout_seconds=0),
        dict(base, priority="P000", timeout_seconds=True),
        dict(base, priority="P000", timeout_seconds="not-a-number"),
        dict(base, priority="P000", push="yes"),
        dict(base, priority="P000", verify_hosts=""),
        dict(base, priority="P000", verify_units=[1]),
        dict(base, priority="P000", repo="*"),
        dict(base, priority="P000", repo="**"),
        dict(base, priority="P000", repo="a*b*c"),
        dict(base, priority="P000", repo="net work-*"),
        dict(base, priority="P000", repo="net/*"),
        dict(base, priority="P000", repo=""),
        dict(base, priority="P000", acceptance_commands="make test"),
        dict(base, priority="P000", acceptance_commands=[""]),
        dict(base, priority="P000", acceptance_commands=["ok", 1]),
        dict(base, priority="P000", acceptance_commands={"cmd": "x"}),
    ):
        assert checker_rc(bad) != 0, f"checker accepted invalid task: {bad}"
    assert checker_rc(dict(
        base,
        priority="P000",
        push=False,
        timeout_seconds=30,
        verify_hosts=["s-agents"],
        verify_units=["agent-queue"],
        repo="network-*",
        acceptance_commands=["python3 -m py_compile agent-queue.py", "true"],
    )) == 0, "valid wildcard repo + acceptance_commands rejected"
    assert checker_rc(dict(base, priority="P000", acceptance_commands=[])) == 0
    assert checker_rc(dict(base, priority="P200", branch="testing", repo="network-*")) == 0
    assert checker_rc(dict(base, priority="P100", branch="preprod/x", repo="net*-core")) == 0
    for valid_repo in ("nixos", "network-*", "s-*-new", "a.b_c-*"):
        assert worker.validate_repo_spec(valid_repo) in ("exact", "glob"), valid_repo
        assert checker.valid_repo_spec(valid_repo), valid_repo

    # Queue lane validation: P200-P999 only in testing-queue.json; P000-P199
    # must not be placed in the testing queue (otherwise the worker looks in
    # the wrong queue file and rejects the task as already consumed).
    assert checker.validate(
        "agent-queue/queue.json",
        json.dumps({"tasks": [dict(base, priority="P100", branch="preprod/example-task")]}),
    ) == 0
    assert checker.validate(
        "agent-queue/testing-queue.json",
        json.dumps({"tasks": [dict(base, priority="P200", branch="testing")]}),
    ) == 0
    assert checker.validate(
        "agent-queue/queue.json",
        json.dumps({"tasks": [dict(base, priority="P200", branch="testing")]}),
    ) != 0, "P200 accepted in main queue"
    assert checker.validate(
        "agent-queue/testing-queue.json",
        json.dumps({"tasks": [dict(base, priority="P100", branch="preprod/example-task")]}),
    ) != 0, "P100 accepted in testing queue"

    # The canonical queue lives in the private agent-queue repo; validate any
    # queue files that are present here (the queue repo validator covers its
    # own files) and keep the worker/policy checks above mandatory.
    for rel in checker.QUEUE_FILES:
        path = ROOT / rel
        if not path.is_file():
            continue
        raw = path.read_text(encoding="utf-8")
        assert checker.validate(rel, raw) == 0, rel
        data = json.loads(raw)
        for task in data["tasks"]:
            priority = task["priority"]
            number = int(priority[1:])
            if rel.endswith("testing-queue.json"):
                assert number >= 200, (rel, task["id"], priority)
            if priority == "P100" or 100 <= number < 200:
                if task.get("branch"):
                    assert task["branch"] not in {
                        "main", "refs/heads/main", "testing", "refs/heads/testing"
                    }, (task["id"], task["branch"])

    readme_path = ROOT / "agent-queue/README.md"
    if readme_path.is_file():
        readme = readme_path.read_text(encoding="utf-8")
        for marker in (
            "P000-P099", "P100-P199", "P200-P999",
            "P099", "P100", "P199", "P200", "P999",
            "p1_created_notify_p0", "p2_feature_request_notify_p1",
            "p1_included_in_p0_merge_notify_requester",
        ):
            assert marker in readme, f"README missing {marker}"
        examples = []
        for line in readme.splitlines():
            stripped = line.strip()
            if stripped.startswith('{"id":'):
                example = json.loads(stripped)
                rc = checker.validate("README-example", json.dumps({"tasks": [example]}))
                assert rc == 0, f"README example failed validation: {stripped}"
                examples.append(example)
        assert {e["priority"] for e in examples} >= {
            "P099", "P100", "P199", "P200", "P999"
        }
        assert not any(
            legacy in readme for legacy in ("P000-P299", "P200-P299", "P0xx", "P1xx", "P2xx")
        )
        for marker in (
            "acceptance_commands",
            "run-all-tests.sh",
            "repo-index.json",
            "repo-selection.json",
            "selected_repos",
            "repo_commits",
        ):
            assert marker in readme, f"README missing {marker}"

    for rel in (
        "agent-queue/README.md",
        "docs/nonprod-testing-lane.md",
        "docs/p0xx-breakglass.md",
        "docs/agent-watchers.md",
    ):
        path = ROOT / rel
        if not path.is_file():
            continue
        text = path.read_text(encoding="utf-8").replace("`", "")
        for band in ("P000-P099", "P100-P199", "P200-P999"):
            assert band in text, (rel, band)
    print(
        "priority-band hermetic tests passed: bands/order/policy boundaries, "
        "queue migration, README examples and docs, wildcard repo specs and "
        "acceptance_commands validation"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
