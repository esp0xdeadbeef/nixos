#!/usr/bin/env python3
"""Materialize context-platform k3s manifests from SOPS context domains.

The Nix-rendered bundle contains no domain literals: ingress hosts are
placeholders keyed by context name. Runtime SOPS domains are substituted here;
a missing/empty/invalid domain or an unresolved placeholder fails closed.
Secret values are never printed.
"""
from __future__ import annotations

import argparse
import ipaddress
import json
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

PLACEHOLDER_RE = re.compile(r"__SOPS_CONTEXT_DOMAIN_([A-Z0-9_-]+)__")
HOST_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$")


def safe_domain(value: str) -> bool:
    return bool(value) and value.endswith(".invalid") is False and HOST_RE.match(value) is not None and ".." not in value


def validate_allowlist(path: Path, environment: str) -> int:
    if not path.is_file() or path.stat().st_size == 0:
        raise SystemExit("render-context-manifests: egress allowlist SOPS material is missing")
    data = json.loads(path.read_text())
    if not isinstance(data, dict):
        raise SystemExit("render-context-manifests: egress allowlist must be an object")
    entries = data.get("allow")
    if not isinstance(entries, list) or not entries:
        raise SystemExit("render-context-manifests: egress allowlist is empty; fail closed")
    if data.get("failClosed") is not True:
        raise SystemExit("render-context-manifests: egress allowlist must require failClosed=true")
    count = 0
    for entry in entries:
        if not isinstance(entry, str) or not entry.strip():
            raise SystemExit("render-context-manifests: invalid egress allowlist entry")
        value = entry.strip()
        if value in {"*", "0.0.0.0/0", "::/0", "any", "internet"}:
            raise SystemExit("render-context-manifests: wildcard/public egress allowlist entry is forbidden")
        try:
            net = ipaddress.ip_network(value, strict=False)
        except ValueError:
            # Hostnames must be internal/supply-layer names, never public wildcards.
            if "*" in value or not ("." not in value or value.endswith(".internal") or value.endswith(".svc.cluster.local") or value.endswith(".overlay")):
                raise SystemExit("render-context-manifests: non-internal egress host is forbidden")
            if environment == "prod" and value.endswith(".internal") is False and value.endswith(".svc.cluster.local") is False and value.endswith(".overlay") is False:
                raise SystemExit("render-context-manifests: production egress allowlist may only name supply/overlay/internal targets")
        else:
            internal_ranges = [
                ipaddress.ip_network("10.0.0.0/8"),
                ipaddress.ip_network("172.16.0.0/12"),
                ipaddress.ip_network("192.168.0.0/16"),
                ipaddress.ip_network("100.64.0.0/10"),
                ipaddress.ip_network("127.0.0.0/8"),
                ipaddress.ip_network("fd00::/8"),
                ipaddress.ip_network("::1/128"),
            ]
            if environment == "prod" and not any(net.subnet_of(r) for r in internal_ranges if net.version == r.version):
                raise SystemExit("render-context-manifests: production egress allowlist may not include public networks")
        count += 1
    if data.get("logging") is not True:
        raise SystemExit("render-context-manifests: egress allowlist must declare audit logging")
    return count


def materialize(bundle_path: Path, domains_path: Path, out_dir: Path) -> int:
    bundle = json.loads(bundle_path.read_text())
    if not isinstance(bundle, dict) or not bundle:
        raise SystemExit("render-context-manifests: empty manifest bundle")
    if not domains_path.is_file() or domains_path.stat().st_size == 0:
        raise SystemExit("render-context-manifests: context domain SOPS material is missing")
    domains_raw = json.loads(domains_path.read_text())
    if not isinstance(domains_raw, dict) or not domains_raw:
        raise SystemExit("render-context-manifests: context domain map is empty")
    domains = {}
    for key, value in domains_raw.items():
        if not isinstance(key, str) or not isinstance(value, str):
            continue
        domains[key] = value.strip()

    rendered = {}
    for rel, content in bundle.items():
        if not isinstance(content, str):
            raise SystemExit(f"render-context-manifests: manifest {rel} is not text")
        placeholders = set(PLACEHOLDER_RE.findall(content))
        for sanitized_context in placeholders:
            # Find the owning context via the ingress annotation.
            context_name = None
            try:
                obj = json.loads(content)
                context_name = obj.get("metadata", {}).get("annotations", {}).get("autopersist.io/context")
            except json.JSONDecodeError:
                pass
            if not context_name:
                # Deterministic fallback: compare upper-sanitized name.
                normalized = sanitized_context.replace("-", "_")
                candidates = [k for k in domains if re.sub(r"[^A-Z0-9]", "_", k.upper()) == normalized]
                if len(candidates) == 1:
                    context_name = candidates[0]
            if not context_name:
                raise SystemExit(f"render-context-manifests: cannot resolve placeholder context key for {rel}")
            domain = domains.get(context_name, "")
            if not safe_domain(domain):
                raise SystemExit(f"render-context-manifests: missing or invalid domain for context {context_name} ({rel})")
            content = content.replace(f"__SOPS_CONTEXT_DOMAIN_{sanitized_context}__", domain)
        if PLACEHOLDER_RE.search(content):
            raise SystemExit(f"render-context-manifests: unresolved domain placeholder in {rel}")
        rendered[rel] = content

    out_dir.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix=".context-manifests.", dir=str(out_dir.parent)))
    try:
        for rel, content in rendered.items():
            dest = tmp / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(content if content.endswith("\n") else content + "\n")
        # Replace only the managed manifest subtree.
        target = out_dir
        if target.exists():
            backup = target.with_name(target.name + ".old")
            if backup.exists():
                shutil.rmtree(backup)
            target.rename(backup)
            tmp.rename(target)
            shutil.rmtree(backup)
        else:
            tmp.rename(target)
    finally:
        if tmp.exists():
            shutil.rmtree(tmp)
    return len(rendered)


def selftest() -> int:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        bundle = {
            "contexts/ctx-private/50-ingress.yaml": json.dumps({
                "metadata": {"annotations": {"autopersist.io/context": "private"}},
                "spec": {"rules": [{"host": "__SOPS_CONTEXT_DOMAIN_PRIVATE__"}]},
            }),
        }
        bundle_file = root / "bundle.json"
        bundle_file.write_text(json.dumps(bundle))
        domains = root / "domains.json"
        domains.write_text(json.dumps({"private": "one.test"}))
        out = root / "out" / "contexts"
        count = materialize(bundle_file, domains, out)
        text = (out / "contexts/ctx-private/50-ingress.yaml").read_text()
        assert count == 1 and "one.test" in text and "__SOPS_CONTEXT_DOMAIN_" not in text
        # Missing domain fails closed.
        domains.write_text(json.dumps({}))
        try:
            materialize(bundle_file, domains, out)
            raise AssertionError("missing domain did not fail closed")
        except SystemExit:
            pass
        # Hyphenated context placeholders are substituted, not leaked.
        bundle_file.write_text(json.dumps({"x.yaml": json.dumps({
            "metadata": {"annotations": {"autopersist.io/context": "shared-profiles"}},
            "spec": {"rules": [{"host": "__SOPS_CONTEXT_DOMAIN_SHARED-PROFILES__"}]},
        })}))
        domains.write_text(json.dumps({"shared-profiles": "shared-profiles.one.test"}))
        materialize(bundle_file, domains, out)
        text = (out / "x.yaml").read_text()
        assert "shared-profiles.one.test" in text and "__SOPS_CONTEXT_DOMAIN_" not in text
        # Unresolved placeholder cannot leak through.
        domains.write_text(json.dumps({"private": "one.test", "other": "two.test"}))
        bundle_file.write_text(json.dumps({"x.yaml": json.dumps({"host": "__SOPS_CONTEXT_DOMAIN_UNKNOWN__"})}))
        try:
            materialize(bundle_file, domains, out)
            raise AssertionError("unknown placeholder did not fail closed")
        except SystemExit:
            pass
        # Egress allowlist: valid internal allowlist passes; wildcard/public/missing fails.
        allow = root / "allow.json"
        allow.write_text(json.dumps({"failClosed": True, "logging": True, "allow": ["100.64.0.0/10", "registry.internal"]}))
        assert validate_allowlist(allow, "prod") == 2
        for bad in (
            {"failClosed": True, "logging": True, "allow": ["0.0.0.0/0"]},
            {"failClosed": True, "logging": True, "allow": ["*"]},
            {"failClosed": True, "logging": True, "allow": ["203.0.113.7"]},
            {"failClosed": True, "logging": True, "allow": []},
            {"failClosed": False, "logging": True, "allow": ["100.64.0.0/10"]},
            {"failClosed": True, "logging": False, "allow": ["100.64.0.0/10"]},
        ):
            allow.write_text(json.dumps(bad))
            try:
                validate_allowlist(allow, "prod")
                raise AssertionError(f"bad allowlist passed: {bad}")
            except SystemExit:
                pass
    print("render-context-manifests: selftest PASS")
    return 0


def main() -> int:
    if "--selftest" in sys.argv[1:]:
        return selftest()
    ap = argparse.ArgumentParser()
    ap.add_argument("--bundle", required=True)
    ap.add_argument("--domains", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--environment", required=True)
    ap.add_argument("--site", required=True)
    ap.add_argument("--allowlist", required=True)
    args = ap.parse_args()
    validate_allowlist(Path(args.allowlist), args.environment)
    count = materialize(Path(args.bundle), Path(args.domains), Path(args.out))
    print(f"render-context-manifests: materialized {count} manifests and validated fail-closed egress allowlist for {args.site}/{args.environment}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
