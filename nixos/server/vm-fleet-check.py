#!/usr/bin/env python3
"""Report running nixos-shell VMs that are degraded or using an older image."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

DEFAULT_STATE_DIR = "/var/lib/nixos-shell-vm-manager"
DEFAULT_EXPECTED_IMAGES = "/etc/nixos-shell-vm-manager/expected-images.json"
DEFAULT_VM_EXEC = "/run/current-system/sw/bin/vm-exec"
DEFAULT_GUEST_SYSTEMCTL = "/run/current-system/sw/bin/systemctl"


def load_json(path: Path) -> object:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}


def check_vms(
    state_dir: Path,
    expected_images: dict,
    vm_exec: str,
    guest_systemctl: str,
) -> list[str]:
    problems: list[str] = []
    for state_file in sorted(state_dir.glob("*/state.json")):
        vm = state_file.parent.name
        state = load_json(state_file)
        if not isinstance(state, dict) or state.get("phase") != "running":
            continue
        current = (state.get("current") or {}).get("image")
        if not current:
            continue
        try:
            proc = subprocess.run(
                [vm_exec, vm, guest_systemctl, "is-system-running"],
                text=True,
                capture_output=True,
                timeout=5,
            )
            guest_state = (proc.stdout or proc.stderr or "").strip()
            if proc.returncode != 0 or guest_state != "running":
                detail = guest_state or f"exit {proc.returncode}"
                problems.append(f"{vm}: degraded guest system state ({detail})")
        except Exception as exc:
            problems.append(f"{vm}: guest state check failed ({type(exc).__name__})")

        expected = expected_images.get(vm)
        candidate = (state.get("candidate") or {}).get("image")
        if isinstance(expected, str) and expected and expected != current:
            problems.append(
                f"{vm}: older VM image in use (current={current}, expected={expected})"
            )
        elif not expected and candidate and candidate != current:
            problems.append(
                f"{vm}: older VM image in use (current={current}, candidate={candidate})"
            )
    return problems


def selftest() -> None:
    with tempfile.TemporaryDirectory(prefix="vm-fleet-check-selftest-") as tmp:
        root = Path(tmp)
        state_dir = root / "state"
        state_dir.mkdir()

        def write_state(vm: str, **state: object) -> None:
            directory = state_dir / vm
            directory.mkdir()
            (directory / "state.json").write_text(json.dumps(state), encoding="utf-8")

        write_state("vm-healthy", phase="running", current={"image": "/img/ok"}, candidate=None)
        write_state("vm-degraded", phase="running", current={"image": "/img/old"}, candidate=None)
        write_state(
            "vm-idle",
            phase="idle",
            current={"image": "/img/old"},
            candidate={"image": "/img/new"},
        )

        vm_exec = root / "vm-exec"
        vm_exec.write_text(
            '#!/bin/sh\n'
            'if [ "$1" = "vm-degraded" ]; then printf degraded; exit 1; fi\n'
            'printf running\n',
            encoding="utf-8",
        )
        vm_exec.chmod(0o755)

        problems = check_vms(
            state_dir,
            {"vm-healthy": "/img/ok", "vm-degraded": "/img/new"},
            str(vm_exec),
            "/bin/systemctl",
        )
        joined = "\n".join(problems)
        assert "vm-healthy" not in joined, joined
        assert "vm-degraded: degraded guest system state (degraded)" in joined, joined
        assert "vm-degraded: older VM image in use" in joined, joined
        assert "vm-idle" not in joined, joined

        write_state(
            "vm-candidate",
            phase="running",
            current={"image": "/img/old"},
            candidate={"image": "/img/new"},
        )
        problems = check_vms(state_dir, {}, str(vm_exec), "/bin/systemctl")
        assert any(p.startswith("vm-candidate: older VM image in use") for p in problems), problems

    print("vm-fleet-check self-test passed")


def main(argv: list[str]) -> int:
    if "--selftest" in argv:
        selftest()
        return 0
    state_dir = Path(os.environ.get("VM_FLEET_CHECK_STATE_DIR", DEFAULT_STATE_DIR))
    expected_file = Path(
        os.environ.get("VM_FLEET_CHECK_EXPECTED_IMAGES", DEFAULT_EXPECTED_IMAGES)
    )
    expected = load_json(expected_file)
    if not isinstance(expected, dict):
        expected = {}
    vm_exec = os.environ.get("VM_FLEET_CHECK_VM_EXEC", DEFAULT_VM_EXEC)
    guest_systemctl = os.environ.get(
        "VM_FLEET_CHECK_GUEST_SYSTEMCTL", DEFAULT_GUEST_SYSTEMCTL
    )
    for problem in check_vms(state_dir, expected, vm_exec, guest_systemctl):
        print(problem)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
