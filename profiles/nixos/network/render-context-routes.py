#!/usr/bin/env python3
"""Render nginx stream/HTTP context routing and portal upstreams from SOPS JSON.

Input is a JSON object keyed by the environment primary domain. The route table
is validated by the shared `edge_routes.py` model so the same complete Host/SNI
name set drives both the public nginx edge and the per-overlay Unbound
local-data (no fixed portal-host list in DNS beyond the legacy defaults).
"""
from __future__ import annotations

import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(__file__))
import edge_routes  # noqa: E402


def render(
    routes_path: str,
    outdir: str,
    overlay_subnets_path: str | None = None,
    http_port: int = 80,
    tls_fallback_port: int = 4443,
) -> None:
    raw = edge_routes.load_json_document(routes_path, "context_edge_routes")
    if not isinstance(raw, dict) or not raw:
        edge_routes.fail("context_edge_routes is empty or not an object")
    if overlay_subnets_path is not None:
        subnets = edge_routes.load_json_document(overlay_subnets_path, "overlay subnets")
    else:
        subnets = edge_routes.DEFAULT_OVERLAY_SUBNETS
    for label, port in (("http", http_port), ("tls-fallback", tls_fallback_port)):
        if not (1 <= int(port) <= 65535):
            edge_routes.fail(f"invalid context edge {label} port: {port!r}")
    cfg = edge_routes.overlay_config_from_subnets(subnets)
    normalized = edge_routes.validate_routes(raw, cfg)
    routes = normalized
    listen_lines = [f"  listen {int(http_port)};", f"  listen [::]:{int(http_port)};"]
    stream = [
        "map $ssl_preread_server_name $context_edge_tls_backend {",
        "  hostnames;",
        f"  default 127.0.0.1:{int(tls_fallback_port)};",
    ]
    http: list[str] = []
    portal: list[str] = []
    for domain in sorted(routes):
        entry = routes[domain]
        edge_host = entry["host"]
        escaped = re.escape(domain)
        hex32 = edge_routes.HEX32
        one_label = f"(?:admin|client|artex|pentagi|openwebui|shell)-{hex32}"
        custom_nested = f"[A-Za-z0-9-]+\\.{hex32}"
        host_pattern = f"(?:{one_label}|{custom_nested})\\.{escaped}"
        stream.append(f'  "~^{host_pattern}$" {edge_host}:{entry["tls_port"]};')
        for exact in entry["context_hosts"]:
            stream.append(f'  "{exact}" {edge_host}:{entry["tls_port"]};')
            http.extend([
                "server {",
                *listen_lines,
                f'  server_name "{exact}";',
                "  location ^~ /.well-known/acme-challenge/ {",
                f"    proxy_pass http://{entry['admin_app_upstream'][0]}:{entry['admin_app_upstream'][1]};",
                "    proxy_set_header Host $host;",
                "    proxy_connect_timeout 5s;",
                "    proxy_read_timeout 30s;",
                "  }",
                "  location / {",
                f"    proxy_pass http://{edge_host}:{entry['http_port']};",
                "    proxy_http_version 1.1;",
                "    proxy_set_header Host $host;",
                "    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;",
                "    proxy_set_header X-Forwarded-Proto $scheme;",
                '    proxy_set_header Connection "";',
                "    proxy_connect_timeout 5s;",
                "    proxy_read_timeout 60s;",
                "  }",
                "}",
            ])
        http.extend([
            "server {",
            *listen_lines,
            f'  server_name "~^{host_pattern}$";',
            "  location ^~ /.well-known/acme-challenge/ {",
            f"    proxy_pass http://{entry['admin_app_upstream'][0]}:{entry['admin_app_upstream'][1]};",
            "    proxy_set_header Host $host;",
            "    proxy_connect_timeout 5s;",
            "    proxy_read_timeout 30s;",
            "  }",
            "  location / {",
            f"    proxy_pass http://{edge_host}:{entry['http_port']};",
            "    proxy_http_version 1.1;",
            "    proxy_set_header Host $host;",
            "    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;",
            "    proxy_set_header X-Forwarded-Proto $scheme;",
            '    proxy_set_header Connection "";',
            "    proxy_connect_timeout 5s;",
            "    proxy_read_timeout 60s;",
            "  }",
            "}",
        ])
        portal.append(f"  {domain} {entry['portal_upstream'][0]}:{entry['portal_upstream'][1]};")
        for host in entry["portal_hosts"]:
            portal.append(f"  {host} {entry['portal_upstream'][0]}:{entry['portal_upstream'][1]};")
    stream.append("}")
    edge_routes.write_text_atomic(os.path.join(outdir, "context-edge-stream.conf"), "\n".join(stream) + "\n", 0o644)
    edge_routes.write_text_atomic(os.path.join(outdir, "context-edge-http.conf"), "\n".join(http) + "\n", 0o644)
    edge_routes.write_text_atomic(os.path.join(outdir, "portal-map.inc"), "\n".join(portal) + "\n", 0o644)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--overlay-subnets")
    parser.add_argument("--http-port", type=int, default=80)
    parser.add_argument("--tls-fallback-port", type=int, default=4443)
    parser.add_argument("routes_json")
    parser.add_argument("outdir")
    args = parser.parse_args(argv)
    render(args.routes_json, args.outdir, args.overlay_subnets, args.http_port, args.tls_fallback_port)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
