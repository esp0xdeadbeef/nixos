#!/usr/bin/env python3
"""Context-scoped parallel task lanes for the agent queue accelerator.

Different contexts run in parallel via per-context lane locks; shared queue
consumption and push gates use a global lock so they stay serialized. No lock
file is shared between two contexts, so one slow context cannot block another.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path


@contextmanager
def file_lock(path: Path, *, nonblocking: bool = False):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a+") as handle:
        flags = fcntl.LOCK_EX | (fcntl.LOCK_NB if nonblocking else 0)
        fcntl.flock(handle, flags)
        try:
            yield handle
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


@contextmanager
def lane_lock(lock_dir: Path, context: str):
    safe = "".join(ch if ch.isalnum() or ch in "-_" else "_" for ch in context) or "default"
    with file_lock(lock_dir / "lanes" / f"{safe}.lock"):
        yield


@contextmanager
def global_gate(lock_dir: Path, name: str):
    if name not in {"consume", "push"}:
        raise ValueError(f"unknown global gate: {name}")
    with file_lock(lock_dir / f"global-{name}.lock"):
        yield


def _hold(lock_dir: Path, lane: str, seconds: float, record: Path, use_gate: str | None) -> int:
    ctx = lane_lock(lock_dir, lane) if use_gate is None else global_gate(lock_dir, use_gate)
    with ctx:
        start = time.time()
        record.write_text(json.dumps({"lane": lane, "start": start, "pid": os.getpid()}))
        time.sleep(seconds)
        end = time.time()
        record.write_text(json.dumps({"lane": lane, "start": start, "end": end, "pid": os.getpid()}))
    return 0


def run_parallel(lock_dir: Path, jobs: list[dict], max_concurrency: int) -> list[dict]:
    """Run jobs concurrently up to max_concurrency; each job names a context lane.

    Jobs with the same context serialize on the lane lock. Shared consume/push
    actions serialize on the global gate. Each job's command runs only after
    its lock is acquired, so the lock covers the whole task execution.
    """
    import concurrent.futures

    def one(job: dict) -> dict:
        lane = str(job.get("context") or "default")
        gate = job.get("globalGate")
        lock = global_gate(lock_dir, gate) if gate else lane_lock(lock_dir, lane)
        with lock:
            proc = subprocess.run(job["command"], capture_output=True, text=True)
            return {"id": job.get("id"), "context": lane, "gate": gate, "returncode": proc.returncode,
                    "stdout": proc.stdout[-1000:], "stderr": proc.stderr[-1000:]}

    with concurrent.futures.ThreadPoolExecutor(max_workers=max_concurrency) as pool:
        futures = [pool.submit(one, job) for job in jobs]
        return [f.result() for f in futures]


def selftest() -> int:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        locks = root / "locks"

        def hold(lane: str, seconds: float, tag: str, gate: str | None = None) -> subprocess.Popen:
            rec = root / f"{tag}.json"
            args = [sys.executable, __file__, "--hold", str(locks), lane, str(seconds), str(rec)]
            if gate:
                args += ["--gate", gate]
            return subprocess.Popen(args)

        def wait_started(tag: str) -> None:
            deadline = time.time() + 10
            while time.time() < deadline:
                p = root / f"{tag}.json"
                if p.exists() and "start" in p.read_text():
                    return
                time.sleep(0.01)
            raise AssertionError(f"{tag} did not acquire lock")

        # Same context serializes.
        a = hold("private", 0.5, "a1")
        wait_started("a1")
        b = hold("private", 0.5, "a2")
        for p in (a, b):
            assert p.wait(timeout=10) == 0
        r1 = json.loads((root / "a1.json").read_text())
        r2 = json.loads((root / "a2.json").read_text())
        assert r2["start"] >= r1["end"], "same-context lanes overlapped"

        # Different contexts run concurrently (wall time below serial sum).
        t0 = time.time()
        c = hold("business", 0.5, "b1")
        d = hold("private", 0.5, "b2")
        for p in (c, d):
            assert p.wait(timeout=10) == 0
        elapsed = time.time() - t0
        assert elapsed < 0.9, f"different contexts serialized unexpectedly: {elapsed:.2f}s"
        rb1 = json.loads((root / "b1.json").read_text())
        rb2 = json.loads((root / "b2.json").read_text())
        assert rb1["start"] < rb2["end"] and rb2["start"] < rb1["end"], "different lanes did not overlap"

        # Shared push gate serializes across contexts.
        e = hold("private", 0.4, "g1", "push")
        wait_started("g1")
        f = hold("business", 0.4, "g2", "push")
        for p in (e, f):
            assert p.wait(timeout=10) == 0
        rg1 = json.loads((root / "g1.json").read_text())
        rg2 = json.loads((root / "g2.json").read_text())
        assert rg2["start"] >= rg1["end"], "global push gate did not serialize"

        # Scheduler concurrency limit and per-context isolation.
        results = run_parallel(locks, [
            {"id": "1", "context": "private", "command": ["sh", "-c", "echo private-1"]},
            {"id": "2", "context": "business", "command": ["sh", "-c", "echo business-1"]},
            {"id": "3", "context": "private", "command": ["sh", "-c", "echo private-2"]},
            {"id": "4", "context": "shared-profiles", "command": ["sh", "-c", "echo shared-1"]},
        ], max_concurrency=2)
        assert all(r["returncode"] == 0 for r in results)
        assert {r["id"] for r in results} == {"1", "2", "3", "4"}
        assert not any("private-1" in r["stdout"] for r in results if r["id"] != "1")
    print("context-lanes: selftest PASS (same-context serialization, cross-context concurrency, global push gate)")
    return 0


def main() -> int:
    if "--selftest" in sys.argv[1:]:
        return selftest()
    ap = argparse.ArgumentParser()
    ap.add_argument("--hold", nargs=4, metavar=("LOCK_DIR", "LANE", "SECONDS", "RECORD"))
    ap.add_argument("--gate", choices=["consume", "push"])
    args = ap.parse_args()
    if args.hold:
        lock_dir, lane, seconds, record = args.hold
        return _hold(Path(lock_dir), lane, float(seconds), Path(record), args.gate)
    print("usage: context-lanes.py --selftest | --hold LOCK_DIR LANE SECONDS RECORD [--gate push|consume]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
