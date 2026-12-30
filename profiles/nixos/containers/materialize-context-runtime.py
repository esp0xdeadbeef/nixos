#!/usr/bin/env python3
"""Generate the runtime context domain/backup/egress material from SOPS.

The base environment domain stays encrypted in SOPS; this service derives the
per-context domains and the non-secret fail-closed backup/egress runtime files
so the context renderer never sees repo literals or missing files.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tempfile
from pathlib import Path

LABEL_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$")
HOST_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$")

ALLOWLIST = {
    "failClosed": True,
    "logging": True,
    "allow": [
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "100.64.0.0/10",
        "127.0.0.0/8",
        "fd00::/8",
        "::1/128",
        "registry.internal",
        "cache.internal",
    ],
}


def base_domain(path: Path) -> str:
    if not path.is_file() or path.stat().st_size == 0:
        raise SystemExit(f"context-runtime: base domain secret missing: {path}")
    tokens = [t for t in re.split(r"[\s,]+", path.read_text().strip()) if t]
    if not tokens:
        raise SystemExit("context-runtime: base domain secret is empty")
    value = tokens[0].strip().rstrip(".")
    if not HOST_RE.match(value) or "." not in value or value.endswith(".invalid") or ".." in value:
        raise SystemExit("context-runtime: base domain secret is not a valid domain")
    return value


def write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w") as fh:
            json.dump(data, fh, sort_keys=True)
            fh.write("\n")
        os.chmod(tmp_name, 0o600)
        os.replace(tmp_name, path)
    finally:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)


def materialize(base_file: Path, out_dir: Path, contexts: list[str]) -> None:
    domain = base_domain(base_file)
    if not contexts:
        raise SystemExit("context-runtime: no contexts in realization")
    domains = {}
    for context in contexts:
        if not LABEL_RE.match(context):
            raise SystemExit(f"context-runtime: invalid context name: {context}")
        domains[context] = f"{context}.{domain}"
    write_json(out_dir / "context-domains.json", domains)
    write_json(
        out_dir / "context-backup.json",
        {"mode": "encrypted", "liveCrossSiteCifs": False},
    )
    write_json(out_dir / "context-egress-allowlist.json", ALLOWLIST)


def selftest() -> int:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        base = root / "base"
        base.write_text("one.test\n")
        out = root / "out"
        materialize(base, out, ["private", "shared-profiles", "client"])
        domains = json.loads((out / "context-domains.json").read_text())
        assert domains["shared-profiles"] == "shared-profiles.one.test"
        assert domains["client"] == "client.one.test"
        allow = json.loads((out / "context-egress-allowlist.json").read_text())
        assert allow["failClosed"] is True and allow["logging"] is True
        for bad in ("", "bad..test", "x.invalid", "not_a_domain", "not a domain"):
            base.write_text(bad)
            try:
                materialize(base, out, ["private"])
                raise AssertionError(f"bad base domain accepted: {bad!r}")
            except SystemExit:
                pass
        base.write_text("one.test")
        try:
            materialize(base, out, ["../bad"])
            raise AssertionError("bad context accepted")
        except SystemExit:
            pass
    print("context-runtime: selftest PASS")
    return 0


def main() -> int:
    if "--selftest" in sys.argv[1:]:
        return selftest()
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-domain-file", required=True)
    ap.add_argument("--out-dir", default="/run/secrets")
    ap.add_argument("--contexts", required=True, help="comma-separated context names")
    args = ap.parse_args()
    contexts = [c.strip() for c in args.contexts.split(",") if c.strip()]
    materialize(Path(args.base_domain_file), Path(args.out_dir), contexts)
    print("context-runtime: materialized")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
