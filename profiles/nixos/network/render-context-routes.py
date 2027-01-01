#!/usr/bin/env python3
"""Render nginx stream/HTTP context routing and portal upstreams from SOPS JSON.

Input is a JSON object keyed by the environment primary domain, e.g.
``{"<domain>": {"environment": "prod", "overlay": "prod", "tls_port": 9445,
"http_port": 9082, "host": "100.67.0.23", "admin_app_upstream":
"100.67.0.23:80", "portal_upstream": "100.67.0.23:80"}}``.
The target `host` is the cluster ingress endpoint on that environment's own
Nebula overlay; the same table works from any edge host that is a member of
the three trust-zone overlays (s-delta or s-gamma). Context hostnames are the
one-label portal/app hosts and explicit custom rules; everything else reaches
the default nginx TLS vhost. Context TLS is passed raw to the owning
environment's edge filter, while portal hostnames go to the environment's
Traefik ingress.
"""
from __future__ import annotations

import json
import os
import re
import sys
import tempfile

DOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$")
PORT_RE = re.compile(r"^[0-9]{1,5}$")
HOST_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9.:-]{0,251}[A-Za-z0-9])?$")
UPSTREAM_RE = re.compile(r"^([A-Za-z0-9](?:[A-Za-z0-9.:-]{0,251}[A-Za-z0-9])?):([0-9]{1,5})$")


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


def parse_upstream(raw: object, label: str) -> tuple[str, int]:
    value = str(raw or "").strip()
    match = UPSTREAM_RE.fullmatch(value)
    if not match:
        raise SystemExit(f"invalid {label} upstream: {value!r}")
    port = int(match.group(2))
    if not (1 <= port <= 65535):
        raise SystemExit(f"invalid {label} upstream port: {value!r}")
    return match.group(1), port


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("usage: render-context-routes.py <routes-json> <outdir>", file=sys.stderr)
        return 2
    secret_path, outdir = argv[1], argv[2]
    with open(secret_path, encoding="utf-8") as handle:
        raw = json.load(handle)
    routes = json.loads(raw) if isinstance(raw, str) else raw
    if not isinstance(routes, dict) or not routes:
        raise SystemExit("context_edge_routes is empty or not an object")
    stream = [
        "map $ssl_preread_server_name $context_edge_tls_backend {",
        "  hostnames;",
        "  default 127.0.0.1:4443;",
    ]
    http: list[str] = []
    portal: list[str] = []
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
        edge_host = str(entry.get("host") or "127.0.0.1").strip()
        if not HOST_RE.fullmatch(edge_host):
            raise SystemExit(f"invalid context edge host for {domain}")
        environment = entry.get("environment")
        overlay = entry.get("overlay")
        for label, value in (("environment", environment), ("overlay", overlay)):
            if value is not None and value not in ("prod", "preprod", "testing"):
                raise SystemExit(f"invalid context route {label} for {domain}: {value!r}")
        if environment is not None and overlay is not None and environment != overlay:
            raise SystemExit(f"context route environment/overlay mismatch for {domain}")
        admin_host, admin_port = parse_upstream(
            entry.get("admin_app_upstream") or "127.0.0.1:8080", "admin_app"
        )
        portal_host, portal_port = parse_upstream(
            entry.get("portal_upstream") or "127.0.0.1:8080", "portal"
        )
        escaped = re.escape(domain)
        hex32 = "[0-9a-fA-F]{32}"
        one_label = f"(?:admin|client|artex|pentagi|openwebui|shell)-{hex32}"
        custom_nested = f"[A-Za-z0-9-]+\\.{hex32}"
        host_pattern = f"(?:{one_label}|{custom_nested})\\.{escaped}"
        stream.append(
            f'  "~^{host_pattern}$" {edge_host}:{int(tls_port)};'
        )
        http.extend([
            "server {",
            "  listen 80;",
            "  listen [::]:80;",
            f'  server_name "~^{host_pattern}$";',
            "  location ^~ /.well-known/acme-challenge/ {",
            f"    proxy_pass http://{admin_host}:{admin_port};",
            "    proxy_set_header Host $host;",
            "    proxy_connect_timeout 5s;",
            "    proxy_read_timeout 30s;",
            "  }",
            "  location / {",
            f"    proxy_pass http://{edge_host}:{int(http_port)};",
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
        portal.append(f"  {domain} {portal_host}:{portal_port};")
        for label in ("www", "admin", "auth", "client", "registry", "git"):
            portal.append(f"  {label}.{domain} {portal_host}:{portal_port};")
    stream.append("}")
    write(os.path.join(outdir, "context-edge-stream.conf"), "\n".join(stream) + "\n")
    write(os.path.join(outdir, "context-edge-http.conf"), "\n".join(http) + "\n")
    write(os.path.join(outdir, "portal-map.inc"), "\n".join(portal) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
