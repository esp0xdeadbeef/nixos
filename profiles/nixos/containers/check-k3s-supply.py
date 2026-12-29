#!/usr/bin/env python3
"""Validate the decoupled k3s supply-layer contract from SOPS material (URS-83)."""
from __future__ import annotations

import argparse
import ipaddress
import json
import sys
from pathlib import Path


def check(path: Path, environment: str) -> dict:
    if not path.is_file() or path.stat().st_size == 0:
        raise SystemExit(f"check-k3s-supply: supply contract missing or empty: {path}")
    data = json.loads(path.read_text())
    if not isinstance(data, dict) or data.get("mode") != "decoupled":
        raise SystemExit("check-k3s-supply: mode must be decoupled")
    for key in ("registry", "cache", "supplyLayer"):
        if not isinstance(data.get(key), str) or not data[key].strip():
            raise SystemExit(f"check-k3s-supply: missing {key}")
    endpoints = data.get("endpoints")
    if not isinstance(endpoints, list) or not endpoints:
        raise SystemExit("check-k3s-supply: endpoints must be a non-empty list")
    for value in endpoints:
        if not isinstance(value, str) or not value.strip():
            raise SystemExit("check-k3s-supply: invalid endpoint")
        value = value.strip()
        if value in {"*", "0.0.0.0/0", "::/0"} or "*" in value:
            raise SystemExit("check-k3s-supply: wildcard endpoint forbidden")
        try:
            net = ipaddress.ip_network(value, strict=False)
        except ValueError:
            if environment == "prod" and not (value.endswith(".internal") or value.endswith(".svc.cluster.local") or value.endswith(".overlay")):
                raise SystemExit("check-k3s-supply: production supply endpoint must be internal/overlay")
        else:
            if environment == "prod":
                internal = [
                    ipaddress.ip_network("10.0.0.0/8"),
                    ipaddress.ip_network("172.16.0.0/12"),
                    ipaddress.ip_network("192.168.0.0/16"),
                    ipaddress.ip_network("100.64.0.0/10"),
                    ipaddress.ip_network("fd00::/8"),
                ]
                if not any(net.subnet_of(r) for r in internal if net.version == r.version):
                    raise SystemExit("check-k3s-supply: production supply endpoint may not be public internet")
    if data.get("publicInternet") is not False:
        raise SystemExit("check-k3s-supply: publicInternet must be false")
    if data.get("customerProtectedState") is not False:
        raise SystemExit("check-k3s-supply: supply layer must not hold customer protected state")
    return data


def selftest() -> int:
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        good = root / "good.json"
        good.write_text(json.dumps({
            "mode": "decoupled",
            "registry": "registry.internal",
            "cache": "cache.internal",
            "supplyLayer": "s-sigma",
            "endpoints": ["100.64.0.16/32", "registry.internal"],
            "publicInternet": False,
            "customerProtectedState": False,
        }))
        assert check(good, "prod")["mode"] == "decoupled"
        for bad in (
            {"mode": "direct", "registry": "r", "cache": "c", "supplyLayer": "s", "endpoints": ["100.64.0.16/32"], "publicInternet": False, "customerProtectedState": False},
            {"mode": "decoupled", "registry": "r", "cache": "c", "supplyLayer": "s", "endpoints": ["0.0.0.0/0"], "publicInternet": False, "customerProtectedState": False},
            {"mode": "decoupled", "registry": "r", "cache": "c", "supplyLayer": "s", "endpoints": ["203.0.113.5/32"], "publicInternet": False, "customerProtectedState": False},
            {"mode": "decoupled", "registry": "r", "cache": "c", "supplyLayer": "s", "endpoints": ["100.64.0.16/32"], "publicInternet": True, "customerProtectedState": False},
            {"mode": "decoupled", "registry": "r", "cache": "c", "supplyLayer": "s", "endpoints": ["100.64.0.16/32"], "publicInternet": False, "customerProtectedState": True},
        ):
            badf = root / "bad.json"
            badf.write_text(json.dumps(bad))
            try:
                check(badf, "prod")
                raise AssertionError(f"bad supply contract passed: {bad}")
            except SystemExit:
                pass
    print("check-k3s-supply: selftest PASS")
    return 0


def main() -> int:
    if "--selftest" in sys.argv[1:]:
        return selftest()
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", required=True)
    ap.add_argument("--environment", required=True)
    args = ap.parse_args()
    check(Path(args.file), args.environment)
    print(f"check-k3s-supply: PASS ({args.environment})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
