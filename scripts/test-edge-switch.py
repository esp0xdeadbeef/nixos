#!/usr/bin/env python3
"""Hermetic active/passive edge switch and rollback contract (URS-86/87).

No private domains, hosts or secret values are read or printed.
"""
from __future__ import annotations
import json, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

def nix_json(attr: str):
    proc = subprocess.run(
        ["nix", "eval", "--no-write-lock-file", "--json", attr],
        cwd=ROOT, capture_output=True, text=True,
    )
    if proc.returncode != 0:
        raise SystemExit(f"test-edge-switch: FAIL: nix eval {attr}: {proc.stderr[-1500:]}")
    return json.loads(proc.stdout)

def fail(msg):
    raise SystemExit(f"test-edge-switch: FAIL: {msg}")

profile = (ROOT / "profiles/nixos/network/edge-ingress.nix").read_text()
if "services.k3s" in profile:
    fail("portable edge-ingress profile still depends on k3s membership")

selector = """c: {
  enable = c.local.ingress.enable;
  shadow = c.local.ingress.shadow;
  runtimeSops = toString c.local.ingress.runtimeSopsFile;
  listen = c.services.nginx.virtualHosts."_ingress".listen or [];
  stream = c.services.nginx.streamConfig;
  extraCommands = c.networking.firewall.extraCommands;
  services = builtins.attrNames c.systemd.services;
  deployTarget = c.local.edgeDeployTarget.enable or false;
  deployScript = c.systemd.services.s-gamma-edge-deploy-render.script or "";
}"""
delta = nix_json(f".#nixosConfigurations.s-delta.config --apply '{selector}'") if False else None
# nix eval --apply takes a function expression as a string argument after --apply
def host_selector(host):
    proc = subprocess.run(
        ["nix", "eval", "--no-write-lock-file", "--json",
         f".#nixosConfigurations.{host}.config", "--apply", selector],
        cwd=ROOT, capture_output=True, text=True,
    )
    if proc.returncode != 0:
        raise SystemExit(f"test-edge-switch: FAIL: {host}: {proc.stderr[-1500:]}")
    return json.loads(proc.stdout)

delta = host_selector("s-delta")
gamma = host_selector("s-gamma")
if not delta["enable"] or delta["shadow"]:
    fail("s-delta must be the live non-shadow edge")
if not gamma["enable"] or not gamma["shadow"]:
    fail("s-gamma must render the standby shadow edge role")
if "k3s.service" in gamma["services"] or "k3s-agent.service" in gamma["services"]:
    fail("s-gamma edge must not be a k3s member")
gamma_ports = {entry.get("port") for entry in gamma["listen"] if isinstance(entry, dict)}
if 18080 not in gamma_ports or 80 in gamma_ports or 443 in gamma_ports:
    fail(f"s-gamma shadow ports wrong: {sorted(p for p in gamma_ports if p)}")
delta_ports = {entry.get("port") for entry in delta["listen"] if isinstance(entry, dict)}
if 80 not in delta_ports:
    fail(f"s-delta live HTTP port missing: {sorted(p for p in delta_ports if p)}")
if "listen 443;" not in delta["stream"] or "listen 18443;" not in gamma["stream"]:
    fail("edge stream listen ports do not reflect live vs shadow")
for name, cfg in (("s-delta", delta), ("s-gamma", gamma)):
    for iface in ("nebula.prod", "nebula.preprod", "nebula.testing"):
        if iface not in cfg["extraCommands"]:
            fail(f"{name}: cross-overlay forwarding guard missing {iface}")
if not gamma["deployTarget"] or "operator approval marker" not in gamma["deployScript"] or "/run/secrets/" not in gamma["deployScript"]:
    fail("s-gamma SOPS-only operator-approved deploy target missing")
if not gamma["runtimeSops"].endswith("/secrets/s-gamma-edge.yaml"):
    fail("s-gamma edge runtime SOPS document missing")

# Hermetic switch/rollback: same renderer and route table produce deterministic
# config; A -> B -> A rollback restores byte-identical edge config without k3s.
def fixture_routes(hosts, namespaces, ports):
    return {
        f"{env}.example.test": {
            "environment": env, "overlay": env, "namespace": namespaces[env],
            "host": hosts[env], "http_port": ports[env][0], "tls_port": ports[env][1],
            "admin_app_upstream": f"{hosts[env]}:{ports[env][0]}",
            "portal_upstream": f"{hosts[env]}:{ports[env][0]}",
        }
        for env in ("prod", "preprod", "testing")
    }

routes_a = fixture_routes(
    {"prod": "100.67.0.23", "preprod": "100.66.0.21", "testing": "100.68.0.21"},
    {"prod": "admin", "preprod": "staging-admin", "testing": "testing-admin"},
    {"prod": ("9080", "9443"), "preprod": ("9081", "9444"), "testing": ("9082", "9445")},
)
routes_b = fixture_routes(
    {"prod": "100.67.0.24", "preprod": "100.66.0.22", "testing": "100.68.0.22"},
    {"prod": "admin-b", "preprod": "staging-admin-b", "testing": "testing-admin-b"},
    {"prod": ("9090", "9453"), "preprod": ("9091", "9454"), "testing": ("9092", "9455")},
)
def render(routes):
    with tempfile.TemporaryDirectory() as td:
        rf = Path(td) / "routes.json"
        rf.write_text(json.dumps(routes))
        out = Path(td) / "out"
        out.mkdir()
        proc = subprocess.run(
            [sys.executable, "profiles/nixos/network/render-context-routes.py", str(rf), str(out)],
            cwd=ROOT, capture_output=True, text=True,
        )
        if proc.returncode != 0:
            raise SystemExit(f"test-edge-switch: FAIL: render: {proc.stderr}")
        return {p.name: p.read_text() for p in sorted(out.iterdir())}

a1 = render(routes_a)
b1 = render(routes_b)
a2 = render(routes_a)
if a1 != a2:
    fail("rollback did not restore byte-identical edge config")
if a1 == b1:
    fail("switch did not change edge config")
print("test-edge-switch: PASS (active s-delta, shadow s-gamma, shared overlay routes, deterministic switch/rollback, SOPS-only deploy target)")
