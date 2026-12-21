#!/usr/bin/env python3
"""Render containerd registry mirrors for s-delta from the SOPS route map.

`s-delta` is the ingress k3s agent; pods scheduled on it (edge-filter, ServiceLB
helpers) must pull the same revisioned admin image as the control-plane nodes.
The in-cluster registry is reachable by its cluster DNS name through CoreDNS, so
the mirror endpoint never depends on the public edge hairpin or a ClusterIP
literal.
"""
from __future__ import annotations

import json
import re
import sys

DOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$")
NAMESPACE_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: render-k3s-registry-mirrors.py <routes-json>", file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as handle:
        raw = json.load(handle)
    routes = json.loads(raw) if isinstance(raw, str) else raw
    if not isinstance(routes, dict):
        raise SystemExit("context_edge_routes is not an object")
    lines = ["mirrors:"]
    found = 0
    for domain in sorted(routes):
        domain = str(domain).strip().lower().rstrip(".")
        if not DOMAIN_RE.fullmatch(domain) or ".." in domain:
            raise SystemExit(f"invalid registry domain: {domain!r}")
        entry = routes[domain]
        if not isinstance(entry, dict):
            raise SystemExit(f"invalid route entry for {domain}")
        namespace = str(entry.get("namespace", "")).strip()
        if not NAMESPACE_RE.fullmatch(namespace):
            raise SystemExit(f"missing or invalid namespace for {domain}")
        lines.extend([
            f"  registry.{domain}:",
            "    endpoint:",
            f"      - http://autopersist-registry.{namespace}.svc.cluster.local:5000",
        ])
        found += 1
    if not found:
        raise SystemExit("no registry mirrors configured")
    sys.stdout.write("\n".join(lines) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
