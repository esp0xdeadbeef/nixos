#!/usr/bin/env python3
"""Node-identity fencing for generic s-k3s nodes (FS/generic image requirement).

A Kubernetes Lease named <prefix>-<nodeName> in kube-system records the active
instance id. A second active instance with the same node identity fails closed
and stops k3s instead of running split-brain with one identity. A stale lease
(holder silent beyond the timeout) may be taken over so replacement works.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import secrets
import subprocess
import sys
import time
from pathlib import Path


def now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_time(value: str) -> dt.datetime | None:
    if not value:
        return None
    try:
        return dt.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
    except ValueError:
        return None


def read_or_create_instance_id(path: Path) -> str:
    if path.is_file():
        value = path.read_text().strip()
        if value:
            return value
    path.parent.mkdir(parents=True, exist_ok=True)
    value = f"{os.uname().nodename}-{secrets.token_hex(16)}"
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as handle:
        handle.write(value + "\n")
    return value


class KubectlStore:
    def __init__(self, kubectl: str):
        self.kubectl = kubectl
        self.prefix = ["kubectl"] if Path(kubectl).name == "k3s" else []

    def _run(self, args: list[str], stdin: str | None = None):
        return subprocess.run([self.kubectl] + self.prefix + args, input=stdin, capture_output=True, text=True)

    def get(self, namespace: str, name: str) -> dict | None:
        proc = self._run(["-n", namespace, "get", "lease", name, "-o", "json"])
        if proc.returncode != 0:
            if "NotFound" in proc.stderr or "not found" in proc.stderr.lower():
                return None
            raise RuntimeError(f"kubectl get lease failed: {proc.stderr.strip()}")
        return json.loads(proc.stdout)

    def create(self, namespace: str, obj: dict) -> bool:
        proc = self._run(["create", "-f", "-"], stdin=json.dumps(obj))
        if proc.returncode == 0:
            return True
        if "AlreadyExists" in proc.stderr or "already exists" in proc.stderr.lower():
            return False
        raise RuntimeError(f"kubectl create lease failed: {proc.stderr.strip()}")

    def update(self, namespace: str, name: str, spec: dict) -> None:
        body = json.dumps({"spec": spec})
        proc = self._run(["-n", namespace, "patch", "lease", name, "--type", "merge", "-p", body])
        if proc.returncode != 0:
            raise RuntimeError(f"kubectl patch lease failed: {proc.stderr.strip()}")


def check_and_claim(store, namespace: str, lease_name: str, instance_id: str,
                    timeout_seconds: int, now: dt.datetime | None = None) -> tuple[bool, str]:
    """Return (allowed, reason); never mutates a valid lease owned by another instance."""
    current = now or dt.datetime.now(dt.timezone.utc)
    lease = store.get(namespace, lease_name)
    spec = {
        "holderIdentity": instance_id,
        "leaseDurationSeconds": timeout_seconds,
        "renewTime": current.strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    if lease is None:
        obj = {
            "apiVersion": "coordination.k8s.io/v1",
            "kind": "Lease",
            "metadata": {"name": lease_name, "namespace": namespace},
            "spec": spec,
        }
        if store.create(namespace, obj):
            return True, "claimed"
        lease = store.get(namespace, lease_name)
        if lease is None:
            raise RuntimeError("lease disappeared during fencing claim")
    existing = lease.get("spec", {}) if isinstance(lease, dict) else {}
    holder = str(existing.get("holderIdentity") or "")
    if holder == instance_id:
        store.update(namespace, lease_name, spec)
        return True, "renewed"
    renewed_at = parse_time(str(existing.get("renewTime") or ""))
    age = None if renewed_at is None else (current - renewed_at).total_seconds()
    if age is not None and age <= timeout_seconds:
        return False, f"identity held by another active instance (lease renewal {age:.0f}s ago)"
    # Stale holder: replacement instance may take over after the timeout.
    store.update(namespace, lease_name, spec)
    return True, "took-over-stale"


def selftest() -> int:
    class Store:
        def __init__(self):
            self.obj = None

        def get(self, namespace, name):
            return self.obj

        def create(self, namespace, obj):
            if self.obj is not None:
                return False
            self.obj = obj
            return True

        def update(self, namespace, name, spec):
            self.obj["spec"] = spec

    store = Store()
    t0 = dt.datetime(2026, 1, 1, tzinfo=dt.timezone.utc)
    ok, reason = check_and_claim(store, "kube-system", "fence-node", "instance-a", 30, t0)
    assert ok and reason == "claimed", (ok, reason)
    ok, reason = check_and_claim(store, "kube-system", "fence-node", "instance-b", 30, t0 + dt.timedelta(seconds=5))
    assert not ok and "held" in reason, (ok, reason)
    ok, reason = check_and_claim(store, "kube-system", "fence-node", "instance-a", 30, t0 + dt.timedelta(seconds=10))
    assert ok and reason == "renewed", (ok, reason)
    ok, reason = check_and_claim(store, "kube-system", "fence-node", "instance-b", 30, t0 + dt.timedelta(seconds=60))
    assert ok and reason == "took-over-stale", (ok, reason)
    # Read persistent instance id file only once.
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        path = Path(td) / "id"
        a = read_or_create_instance_id(path)
        b = read_or_create_instance_id(path)
        assert a == b and len(a) > 10
    print("k3s-fence: selftest PASS")
    return 0


def main() -> int:
    if "--selftest" in sys.argv[1:]:
        return selftest()
    ap = argparse.ArgumentParser()
    ap.add_argument("--kubectl", default="k3s")
    ap.add_argument("--node-name", required=True)
    ap.add_argument("--instance-id-file", default="/persist/etc/k3s-instance-id")
    ap.add_argument("--lease-prefix", default="autopersist-node-fence")
    ap.add_argument("--interval", type=int, default=10)
    ap.add_argument("--stop-command", default="systemctl stop k3s.service")
    ap.add_argument("--once", action="store_true")
    args = ap.parse_args()
    instance_id = read_or_create_instance_id(Path(args.instance_id_file))
    lease_name = f"{args.lease_prefix}-{args.node_name}"[:63]
    timeout = max(args.interval * 3, 30)
    store = KubectlStore(args.kubectl)
    while True:
        try:
            allowed, reason = check_and_claim(store, "kube-system", lease_name, instance_id, timeout)
        except Exception as exc:  # API not ready yet (or unreachable): retry, never claim
            print(f"k3s-fence: {args.node_name}: lease check pending: {exc}", file=sys.stderr)
            if args.once:
                return 1
            time.sleep(args.interval)
            continue
        if not allowed:
            print(f"k3s-fence: {args.node_name}: FENCED: {reason}; stopping k3s", file=sys.stderr)
            subprocess.run(args.stop_command.split(), check=False)
            return 3
        if args.once:
            print(f"k3s-fence: {args.node_name}: {reason}")
            return 0
        time.sleep(args.interval)


if __name__ == "__main__":
    raise SystemExit(main())
