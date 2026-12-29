#!/usr/bin/env python3
"""Key-level SOPS checks for the three trust-zone cluster overlays and routes.

Decrypts only the routing/domain documents, never prints domains, addresses,
tokens or private values. Run from the repository root on a host whose age
identity is a recipient of the routing documents.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

EXPECTED = {
    "prod": {"namespace": "admin", "host_prefix": "100.67.", "ports": ("9080", "9443")},
    "preprod": {"namespace": "staging-admin", "host_prefix": "100.66.", "ports": ("9081", "9444")},
    "testing": {"namespace": "testing-admin", "host_prefix": "100.68.", "ports": ("9082", "9445")},
}


def sops_json(path: str) -> dict:
    out = subprocess.run(
        ["sops", "-d", "--output-type", "json", path],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    ).stdout
    return json.loads(out)


def parse_env(text: str) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in text.splitlines():
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] == '"':
            value = value[1:-1]
        values[key.strip()] = value
    return values


def fail(msg: str) -> None:
    raise SystemExit(f"check-nebula-routing: FAIL: {msg}")


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    os.chdir(root)

    runtime = sops_json("secrets/s-delta-runtime.yaml")
    routes = json.loads(runtime["context_edge_routes"])
    if len(routes) != 3:
        fail(f"expected 3 environment domains in context_edge_routes, got {len(routes)}")
    domains_by_env: dict[str, set[str]] = {env: set() for env in EXPECTED}
    for domain, entry in routes.items():
        env = entry.get("environment")
        if env not in EXPECTED:
            fail(f"route for {domain[:4]}... has invalid environment {env!r}")
        spec = EXPECTED[env]
        if entry.get("overlay") != env:
            fail(f"{env} route overlay mismatch")
        if entry.get("namespace") != spec["namespace"]:
            fail(f"{env} route namespace mismatch")
        host = str(entry.get("host", ""))
        if not host.startswith(spec["host_prefix"]) or host == "127.0.0.1":
            fail(f"{env} route host is not on its own overlay")
        if (str(entry.get("http_port")), str(entry.get("tls_port"))) != spec["ports"]:
            fail(f"{env} route ports are not its per-environment ports")
        for upstream_key in ("admin_app_upstream", "portal_upstream"):
            upstream = str(entry.get(upstream_key, ""))
            if not upstream.startswith(host + ":"):
                fail(f"{env} route {upstream_key} does not point at the environment ingress")
        domains_by_env[env].add(domain)

    if any(not v for v in domains_by_env.values()):
        fail("one of prod/preprod/testing has no routed domain")

    security_txt = set(str(runtime["security_txt_domains"]).split())
    if security_txt != set(routes):
        fail("security_txt_domains does not match the routed environment domains")

    env_vars = parse_env(str(runtime["ingress"]["env"]))
    tls_names = set(env_vars.get("INGRESS_TLS_DOMAINS", "").split())
    for domain in routes:
        for name in (domain, f"www.{domain}", f"admin.{domain}", f"*.{domain}"):
            if name not in tls_names:
                fail("INGRESS_TLS_DOMAINS does not cover all environment hosts")
    if env_vars.get("INGRESS_CERT_NAME") not in routes:
        fail("INGRESS_CERT_NAME is not one of the routed domains")

    # The same route table is shipped to s-gamma for the active-passive edge.
    gamma_edge = sops_json("secrets/s-gamma-edge.yaml")
    if gamma_edge.get("context_edge_routes") != runtime["context_edge_routes"]:
        fail("s-gamma-edge context_edge_routes differs from s-delta-runtime")
    if gamma_edge.get("security_txt_domains") != runtime["security_txt_domains"]:
        fail("s-gamma-edge security_txt_domains differs from s-delta-runtime")
    if gamma_edge.get("ingress/env") != runtime["ingress"]["env"]:
        fail("s-gamma-edge ingress env differs from s-delta-runtime")

    # Render the table through the real renderer to prove it is valid nginx
    # config and contains no old local shared ingress address in route lines.
    with tempfile.TemporaryDirectory() as tmp:
        routes_file = Path(tmp) / "routes.json"
        routes_file.write_text(json.dumps(routes))
        subprocess.run(
            [sys.executable, "profiles/nixos/network/render-context-routes.py", str(routes_file), tmp],
            check=True,
        )
        for name in ("context-edge-stream.conf", "context-edge-http.conf", "portal-map.inc"):
            text = (Path(tmp) / name).read_text()
            if "127.0.0.1:8080" in text:
                fail(f"{name} still contains the old local shared ingress")
        for env, spec in EXPECTED.items():
            hosts = {entry["host"] for entry in routes.values() if entry["environment"] == env}
            rendered = "\n".join(
                (Path(tmp) / name).read_text()
                for name in ("context-edge-stream.conf", "context-edge-http.conf", "portal-map.inc")
            )
            if not any(h in rendered for h in hosts):
                fail(f"{env} overlay ingress host missing from rendered nginx config")

    # Each trust zone has a distinct CA and distinct host certificates.
    ca_crts = {}
    host_crts = {}
    host_keys = {}
    for env in EXPECTED:
        ca_doc = sops_json(f"secrets/nebula-{env}-ca.yaml")
        ca_crts[env] = ca_doc["ca_crt"]
        cert_doc = sops_json(f"secrets/s-gamma-{env}-nebula.yaml")
        host_crts[env] = cert_doc[f"nebula-{env}-host-crt"]
        host_keys[env] = cert_doc[f"nebula-{env}-host-key"]
        if "BEGIN NEBULA CERTIFICATE" not in ca_crts[env] or "BEGIN NEBULA CERTIFICATE" not in host_crts[env]:
            fail(f"{env} overlay CA/cert is not a Nebula certificate")
    if len(set(ca_crts.values())) != len(EXPECTED):
        fail("overlay CAs are not distinct between environments")
    if len(set(host_crts.values())) != len(EXPECTED):
        fail("overlay host certificates are not distinct between environments")
    if len(set(host_keys.values())) != len(EXPECTED):
        fail("overlay host keys are not distinct between environments")

    # Per-environment SOPS domain ownership and retirement of the old shared list.
    shared = sops_json("secrets/k3s-cluster.yaml")
    if str(shared.get("domains", {}).get("web", "UNSET")) != "":
        fail("secrets/k3s-cluster.yaml domains/web is not empty/retired")
    preprod_domains = set(str(sops_json("secrets/k3s-cluster-staging.yaml")["domains"]).split())
    testing_domains = set(str(sops_json("secrets/k3s-cluster-testing.yaml")["domains"]).split())
    if preprod_domains != domains_by_env["preprod"]:
        fail("preprod route domains do not match secrets/k3s-cluster-staging.yaml domains")
    if testing_domains != domains_by_env["testing"]:
        fail("testing route domains do not match secrets/k3s-cluster-testing.yaml domains")
    if domains_by_env["preprod"] & domains_by_env["testing"]:
        fail("preprod and testing domain sets overlap")
    if domains_by_env["prod"] in (domains_by_env["preprod"], domains_by_env["testing"]):
        fail("prod domain set overlaps another environment")

    print(
        "check-nebula-routing: PASS (3 environment domains routed to their own overlay, "
        "preprod/testing SOPS domain ownership matches routes, shared domains/web retired, "
        "s-gamma edge route table identical)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
