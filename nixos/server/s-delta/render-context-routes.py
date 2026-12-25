#!/usr/bin/env python3
"""Render nginx stream/HTTP context routing from a SOPS JSON map.

Input is a JSON object keyed by the environment primary domain, e.g.
``{"<domain>": {"tls_port": 9445, "http_port": 9082}}``.  Context hostnames are
the one-label portal/app hosts (``<prefix>-<32-hex-client-id>.<domain>``) and
explicit custom rules (``<label>.<32-hex-client-id>.<domain>``); everything
else keeps the existing nginx TLS vhost on 127.0.0.1:4443.  Context TLS is
passed raw to the per-context edge filter (no termination here); context HTTP
goes to that environment's edge filter HTTP listener, which still enforces the
exact hostname registry and fails closed.
"""
from __future__ import annotations

import json
import os
import re
import sys
import tempfile

DOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$")
PORT_RE = re.compile(r"^[0-9]{1,5}$")


def write(path: str, text: str) -> None:
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".context-routes.", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("usage: render-context-routes.py <routes-json> <outdir>", file=sys.stderr)
        return 2
    secret_path, outdir = argv[1], argv[2]
    with open(secret_path, encoding="utf-8") as handle:
        raw = json.load(handle)
    if isinstance(raw, str):
        routes = json.loads(raw)
    else:
        routes = raw
    if not isinstance(routes, dict) or not routes:
        raise SystemExit("context_edge_routes is empty or not an object")
    stream = [
        "map $ssl_preread_server_name $context_edge_tls_backend {",
        "  hostnames;",
        "  default 127.0.0.1:4443;",
    ]
    http: list[str] = []
    domains: list[str] = []
    for domain in sorted(routes):
        domain = str(domain).strip().lower().rstrip(".")
        if not DOMAIN_RE.fullmatch(domain) or ".." in domain:
            raise SystemExit(f"invalid context route domain: {domain!r}")
        entry = routes[domain]
        if not isinstance(entry, dict):
            raise SystemExit(f"invalid context route entry for {domain}")
        tls_port = str(entry.get("tls_port", "")).strip()
        http_port = str(entry.get("http_port", "")).strip()
        if not PORT_RE.fullmatch(tls_port) or not (1 <= int(tls_port) <= 65535):
            raise SystemExit(f"invalid context edge TLS port for {domain}")
        if not PORT_RE.fullmatch(http_port) or not (1 <= int(http_port) <= 65535):
            raise SystemExit(f"invalid context edge HTTP port for {domain}")
        escaped = re.escape(domain)
        hex32 = "[0-9a-fA-F]{32}"
        one_label = f"(?:admin|client|artex|pentagi|openwebui|shell)-{hex32}"
        custom_nested = f"[A-Za-z0-9-]+\\.{hex32}"
        host_pattern = f"(?:{one_label}|{custom_nested})\\.{escaped}"
        stream.append(
            f'  "~^{host_pattern}$" 127.0.0.1:{int(tls_port)};'
        )
        http.extend([
            "server {",
            "  listen 80;",
            "  listen [::]:80;",
            f'  server_name "~^{host_pattern}$";',
            "  location ^~ /.well-known/acme-challenge/ {",
            "    proxy_pass http://admin-app.testing-admin.svc.cluster.local:8080;",
            "    proxy_set_header Host $host;",
            "    proxy_connect_timeout 5s;",
            "    proxy_read_timeout 30s;",
            "  }",
            "  location / {",
            f"    proxy_pass http://127.0.0.1:{int(http_port)};",
            "    proxy_http_version 1.1;",
            "    proxy_set_header Host $host;",
            "    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;",
            "    proxy_set_header X-Forwarded-Proto $scheme;",
            "    proxy_set_header Connection \"\";",
            "    proxy_connect_timeout 5s;",
            "    proxy_read_timeout 60s;",
            "  }",
            "}",
        ])
        domains.append(escaped)
    stream.append("}")
    write(os.path.join(outdir, "context-edge-stream.conf"), "\n".join(stream) + "\n")
    # HTTP regex server blocks are per domain+port; the stream map above is the
    # authoritative list and each block is independently fail-closed by SNI/Host
    # filtering in the edge filter.
    write(os.path.join(outdir, "context-edge-http.conf"), "\n".join(http) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
