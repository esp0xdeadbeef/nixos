#!/usr/bin/env python3
"""Validate the SOPS-only s-gamma deployment target schema (never a repo literal)."""
from __future__ import annotations
import json, sys

def validate(data: dict) -> None:
    if not isinstance(data, dict):
        raise SystemExit("edge target must be a JSON object")
    for key, typ in (("host", str), ("user", str), ("port", int), ("known_hosts", str), ("key_ref", str)):
        if key not in data or not isinstance(data[key], typ) or not str(data[key]).strip():
            raise SystemExit(f"edge target missing/invalid field: {key}")
    if not (1 <= data["port"] <= 65535):
        raise SystemExit("edge target invalid port")
    for key in ("known_hosts", "key_ref"):
        if not str(data[key]).startswith("/run/secrets/"):
            raise SystemExit(f"edge target {key} must be a runtime SOPS path reference")
    if str(data["host"]) in {"0.0.0.0", "::", "localhost"}:
        raise SystemExit("edge target host must be the operator-provided management target")

def main() -> int:
    if "--selftest" in sys.argv[1:]:
        good = {"host": "target.invalid", "user": "deploy", "port": 22,
                "known_hosts": "/run/secrets/s-gamma-edge-known-hosts",
                "key_ref": "/run/secrets/s-gamma-edge-ssh-key"}
        validate(good)
        for bad in (
            {"host": "", "user": "deploy", "port": 22, "known_hosts": "/run/secrets/kh", "key_ref": "/run/secrets/key"},
            {"host": "h", "user": "deploy", "port": 0, "known_hosts": "/run/secrets/kh", "key_ref": "/run/secrets/key"},
            {"host": "h", "user": "deploy", "port": 22, "known_hosts": "/tmp/kh", "key_ref": "/run/secrets/key"},
            {"host": "h", "user": "deploy", "port": 22, "known_hosts": "/run/secrets/kh"},
        ):
            try:
                validate(bad)
                raise AssertionError(f"bad edge target accepted: {bad}")
            except SystemExit:
                pass
        print("check-s-gamma-ssh-target-schema: selftest PASS")
        return 0
    print("check-s-gamma-ssh-target-schema: FAIL: runtime validation runs in the NixOS service; use --selftest", file=sys.stderr)
    return 2

if __name__ == "__main__":
    raise SystemExit(main())
