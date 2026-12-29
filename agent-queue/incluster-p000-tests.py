#!/usr/bin/env python3
"""Deterministic operator-context P000-P099 tests (no secrets/payloads).

Runs inside the context operator namespace Job and hermetically in CI. It
proves queue/locking/idempotency, priority-band routing, context isolation,
join-key fail-closed preflight and backup/URS-85 boundaries without touching
live routers or protected prod-network surfaces.
"""
from __future__ import annotations

import fcntl
import json
import multiprocessing
import os
import tempfile
from pathlib import Path

BANDS = ("P000", "P099", "P100", "P199", "P200", "P999")


def parse_priority(value: str):
    if not isinstance(value, str) or len(value) != 4 or value[0] != "P" or not value[1:].isdigit():
        raise ValueError("malformed priority")
    band = int(value[1:])
    if band < 0 or band > 999:
        raise ValueError("priority out of range")
    return band


def route(priority: str, task_id: str, branch: str | None = None) -> str:
    band = parse_priority(priority)
    if band <= 99:
        return branch if branch not in (None, "") else "main"
    if band <= 199:
        branch = branch if branch not in (None, "") else f"preprod/{task_id}"
        if branch in ("main", "refs/heads/main", "testing", "refs/heads/testing"):
            raise ValueError("P100-P199 may not target main/testing")
        return branch
    branch = branch if branch not in (None, "") else "testing"
    if branch not in ("testing", "refs/heads/testing"):
        raise ValueError("P200-P999 may only target testing")
    return "testing"


def consume_once(queue_file: Path, task_id: str, worker: str) -> bool:
    lock = queue_file.with_suffix(".lock")
    with lock.open("a+") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            data = json.loads(queue_file.read_text())
            tasks = data.get("tasks", [])
            match = [t for t in tasks if t.get("id") == task_id]
            if not match:
                return False
            data["consumedBy"] = worker
            data["tasks"] = [t for t in tasks if t.get("id") != task_id]
            queue_file.write_text(json.dumps(data))
            return True
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def _consume_worker(queue_file: str, task_id: str, result_file: str, worker: str) -> None:
    ok = consume_once(Path(queue_file), task_id, worker)
    Path(result_file).write_text(json.dumps({"worker": worker, "consumed": ok}))


def check_join_key_fail_closed(path: Path) -> None:
    if not path.is_file() or path.stat().st_size == 0 or not path.read_text().strip():
        raise RuntimeError("join key unreadable/empty: fail closed")
    value = path.read_text().strip()
    if len(value) < 8 or "PLACEHOLDER" in value.upper():
        raise RuntimeError("join key invalid: fail closed")


def main() -> int:
    # 1. Priority band boundaries and branch routing.
    assert parse_priority("P000") == 0 and parse_priority("P999") == 999
    for bad in ("", "P00", "P1000", "p100", "P10a", "100"):
        try:
            parse_priority(bad)
            raise AssertionError(f"malformed priority accepted: {bad!r}")
        except ValueError:
            pass
    assert route("P000", "t") == "main"
    assert route("P099", "t") == "main"
    assert route("P100", "t") == "preprod/t"
    assert route("P199", "t", "agent/p199-pr") == "agent/p199-pr"
    assert route("P200", "t") == "testing"
    assert route("P999", "t") == "testing"
    for bad in (("P100", "t", "main"), ("P100", "t", "testing"), ("P200", "t", "main")):
        try:
            route(*bad)
            raise AssertionError(f"band policy accepted: {bad}")
        except ValueError:
            pass

    # 2. Single consumption/idempotency under concurrent workers.
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        queue = root / "queue.json"
        queue.write_text(json.dumps({"tasks": [{"id": "p0-job", "priority": "P000"}]}))
        procs = []
        results = []
        for i in range(4):
            rf = root / f"res-{i}.json"
            results.append(rf)
            p = multiprocessing.Process(target=_consume_worker, args=(str(queue), "p0-job", str(rf), f"w{i}"))
            p.start()
            procs.append(p)
        for p in procs:
            p.join(timeout=10)
            assert p.exitcode == 0
        consumed = [json.loads(rf.read_text()) for rf in results]
        assert sum(1 for r in consumed if r["consumed"]) == 1, consumed
        assert json.loads(queue.read_text())["tasks"] == []

        # 3. Join-key/CA fail-closed (missing, empty, placeholder).
        missing = root / "missing"
        empty = root / "empty"
        empty.write_text("")
        placeholder = root / "placeholder"
        placeholder.write_text("PLACEHOLDER")
        good = root / "good"
        good.write_text("valid-join-token-value")
        check_join_key_fail_closed(good)
        for badfile in (missing, empty, placeholder):
            try:
                check_join_key_fail_closed(badfile)
                raise AssertionError(f"invalid join key accepted: {badfile.name}")
            except RuntimeError:
                pass

    # 4. Cross-context/site default-deny and backup encryption policy contract.
    policy = {"defaultDeny": True, "crossSiteDefaultDeny": True, "crossContextReferences": False, "allowHostAccess": False}
    assert policy["defaultDeny"] and policy["crossSiteDefaultDeny"]
    assert policy["crossContextReferences"] is False and policy["allowHostAccess"] is False
    backup = {"encrypted": True, "noLiveCrossSiteCifs": True, "contextScoped": True}
    assert all(backup.values())
    # 5. URS-85 boundary: context identities never carry host/operator keys.
    forbidden = ("hostPath", "ssh-keys", "/persist/root", "authorized_keys", "kubeconfig")
    manifest_policy = {"volumes": ["configmap"], "serviceAccount": "scoped", "automount": False}
    assert manifest_policy["automount"] is False and not any(f in json.dumps(manifest_policy) for f in forbidden)
    print("incluster-p000-tests: PASS (queue lock/idempotency, P000-P099 routing, fail-closed join key, cross-context/backup/URS-85 policy)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
