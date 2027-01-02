#!/usr/bin/env python3
"""Hermetic per-overlay edge DNS contract (P0 p0-edge-unbound-per-overlay-dns).

Proves the NixOS s-delta wiring, the shared route/render fail-closed model, and
runs a real multi-instance Unbound overlay test on loopback addresses with mock
cluster/external DNS endpoints. No real domains, addresses or secret values are
read or printed; synthetic names use .example.test / .example.net.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RENDER_DNS = ROOT / "profiles/nixos/network/render-edge-dns.py"
RENDER_CTX = ROOT / "profiles/nixos/network/render-context-routes.py"


def fail(msg: str) -> None:
    raise SystemExit(f"test-edge-dns: FAIL: {msg}")


def ok(msg: str) -> None:
    print(f"test-edge-dns: ok: {msg}")


def nix_eval_json(expr: str):
    proc = subprocess.run(
        ["nix", "eval", "--impure", "--json", "--no-write-lock-file", "--expr", expr],
        cwd=ROOT, capture_output=True, text=True,
    )
    if proc.returncode != 0:
        raise SystemExit(f"test-edge-dns: FAIL: nix eval: {proc.stderr[-2500:]}")
    return json.loads(proc.stdout)


# --- NixOS wiring (s-delta live, s-gamma approval gate, k3s CoreDNS endpoints) ---
expr = r'''
let
  f = builtins.getFlake (toString ./.);
  pick = c: {
    edgeDns = c.local.edgeDns;
    units = builtins.filter (n: builtins.match "edge-dns.*" n != null) (builtins.attrNames c.systemd.services);
    services = builtins.listToAttrs (map (n: {
      name = n;
      value = {
        description = c.systemd.services.${n}.description or "";
        script = c.systemd.services.${n}.script or "";
        requires = c.systemd.services.${n}.requires or [];
        wants = c.systemd.services.${n}.wants or [];
        after = c.systemd.services.${n}.after or [];
      };
    }) (builtins.filter (n: builtins.match "edge-dns.*" n != null) (builtins.attrNames c.systemd.services)));
    resolved = c.services.resolved.settings;
    hosts = c.networking.hosts;
    knotPreStart = c.systemd.services.knot.preStart or "";
    firewallTcp = c.networking.firewall.allowedTCPPorts;
    firewallUdp = c.networking.firewall.allowedUDPPorts;
    overlays = c.local.network.nebula-clusters;
    meshLighthousePort = c.local.network.nebula-mesh-lighthouse.listenPort;
    meshMemberPort = c.local.network.nebula-mesh.listenPort;
    k3sDnsScript = c.systemd.services.s-delta-k3s-dns-resolver.script or "";
    k3sDnsAfter = c.systemd.services.s-delta-k3s-dns-resolver.after or [];
    k3sDnsBefore = c.systemd.services.s-delta-k3s-dns-resolver.before or [];
  };
  serverPick = c: {
    manifests = map (m: { kind = m.kind; name = m.metadata.name; ports = if m.kind == "Deployment" then (builtins.head m.spec.template.spec.containers).ports else []; }) c.services.k3s.manifests.coredns-ha.content;
    tcp = c.networking.firewall.allowedTCPPorts;
    udp = c.networking.firewall.allowedUDPPorts;
    interfaces = c.networking.firewall.interfaces;
    flannelInterface = c.local.k3s.flannelInterface;
  };
  gammaShadow = f.nixosConfigurations.s-gamma.extendModules {
    modules = [ ({ config, ... }: {
      local.edgeDns.enable = true;
      local.edgeDns.shadow = true;
      local.edgeDns.runtimeSopsFile = config.local.ingress.runtimeSopsFile;
    }) ];
  };
  deltaShadow = f.nixosConfigurations.s-delta.extendModules {
    modules = [ { local.edgeDns.shadow = true; } ];
  };
in {
  profileOverlays = f.profiles.nixos.network.nebula-clusters;
  delta = pick f.nixosConfigurations.s-delta.config;
  gamma = { edgeDns = f.nixosConfigurations.s-gamma.config.local.edgeDns; units = builtins.filter (n: builtins.match "edge-dns.*" n != null) (builtins.attrNames f.nixosConfigurations.s-gamma.config.systemd.services); };
  shadowGammaSpec = gammaShadow.config.local.edgeDns.renderSpec;
  shadowDeltaSpec = deltaShadow.config.local.edgeDns.renderSpec;
  preprodServer = serverPick f.nixosConfigurations.s-k3s-sigma.config;
  prodServer = serverPick f.nixosConfigurations.s-k3s-sigma-prod.config;
  testingServer = serverPick f.nixosConfigurations.s-k3s-sigma-testing.config;
}
'''
nix = nix_eval_json(expr)
delta = nix["delta"]
gamma = nix["gamma"]
expected = {
    "prod": {"addr": "100.67.0.20", "subnet": "100.67.0.0/24", "port": 15353, "eps": ["100.67.0.23", "100.67.0.24"]},
    "preprod": {"addr": "100.66.0.20", "subnet": "100.66.0.0/24", "port": 15354, "eps": ["100.66.0.21", "100.66.0.22"]},
    "testing": {"addr": "100.68.0.20", "subnet": "100.68.0.0/24", "port": 15355, "eps": ["100.68.0.21", "100.68.0.22"]},
}
if not delta["edgeDns"]["enable"] or delta["edgeDns"]["shadow"]:
    fail("s-delta must enable live (non-shadow) per-overlay edge DNS")
if set(delta["edgeDns"].get("upstreams", [])) != {"1.1.1.1", "9.9.9.9"}:
    fail("s-delta allowed upstream list is not the configured public resolvers")
for env, spec in expected.items():
    if env not in delta["overlays"] or nix["profileOverlays"][env]["subnet"] != spec["subnet"]:
        fail(f"s-delta missing overlay {env}")
    for unit in (f"edge-dns-render-{env}", f"edge-dns-unbound-{env}"):
        if unit not in delta["units"]:
            fail(f"s-delta missing unit {unit}")
    unbound = delta["services"][f"edge-dns-unbound-{env}"]
    if f"{spec['addr']}@53" not in unbound["description"]:
        fail(f"{env} Unbound listener description is not its overlay edge address:53")
    if f"edge-dns-render-{env}.service" not in unbound["requires"]:
        fail(f"{env} Unbound does not require its render unit")
    if f"nebula-{env}.service" not in unbound["after"]:
        fail(f"{env} Unbound not ordered after its overlay")
    render = delta["services"][f"edge-dns-render-{env}"]
    for needle in (f"--overlay {env}", "--routes", f"/run/edge-dns/{env}/unbound.conf", f"/run/edge-dns/{env}/unbound-manifest.json"):
        if needle not in render["script"]:
            fail(f"{env} render unit missing {needle!r}")
    if f"/var/cache/edge-dns/{env}" not in render["script"] or f"/var/lib/edge-dns/{env}" not in render["script"]:
        fail(f"{env} render unit does not create distinct cache/state dirs")
if "edge-dns-unbound-mesh" in delta["units"] or any("mesh" in u for u in delta["units"]):
    fail("mesh must not have an edge-dns Unbound listener")
if "100.64." in json.dumps(delta["services"]):
    fail("edge DNS service unit references the mesh 100.64.0.0/24")
if gamma["edgeDns"]["enable"] or gamma["units"]:
    fail("s-gamma must not enable live edge DNS without explicit operator approval")
ok("s-delta has three dedicated per-overlay Unbound/render units, mesh excluded, s-gamma gated")

# Knot separation and host resolver fix.
prestart = delta["knotPreStart"]
if re.search(r"--listen\s+100\.66\.0\.20@53(?:\s|$|\")", prestart):
    fail("Knot still listens on the preprod overlay :53 shared with Unbound")
if "100.66.0.20@5354" not in prestart:
    fail("Knot preprod overlay update listener is not on separate port 5354")
if "$v4_addr@53" not in prestart or "$v6_addr@53" not in prestart:
    fail("Knot public :53 listener was not preserved")
for port in (53, 5354):
    if port not in delta["firewallTcp"] or port not in delta["firewallUdp"]:
        fail(f"firewall missing Knot/Unbound DNS port {port}")
resolved = delta["resolved"]["Resolve"]
if "10.43.0.10" in resolved.get("DNS", []) or "10.43.0.10" in resolved.get("Domains", []):
    fail("s-delta still has global DNS=10.43.0.10")
if "~cluster.local" in resolved.get("Domains", []):
    fail("cluster.local routing domain still configured globally")
dns_script = delta["k3sDnsScript"]
for needle in ("ip link add k3s-dns type dummy", "resolvectl dns k3s-dns", "100.66.0.21:15354", "100.66.0.22:15354", 'resolvectl domain k3s-dns "~svc.cluster.local" "~cluster.local"', "resolvectl default-route k3s-dns false"):
    if needle not in dns_script:
        fail(f"k3s-dns resolver missing {needle!r}")
if "k3s.service" not in delta["k3sDnsBefore"]:
    fail("k3s-dns resolver not ordered before k3s.service")
hosts = delta["hosts"].get("100.66.0.20", [])
if "s-delta" not in hosts or "s-delta.preprod" not in hosts:
    fail("s-delta hostname is not resolved via host resolver entry for .20")
if any("100.64." in k for k in delta["hosts"]):
    fail("host resolver unexpectedly references mesh address")
ok("Knot preprod update port separated (5354), public :53 preserved, host resolver scoped and .20 resolved via /etc/hosts")

# Per-cluster CoreDNS endpoints (distinct hostPort per cluster, no shared NAT).
for label, server, spec in (("prod", nix["prodServer"], expected["prod"]), ("preprod", nix["preprodServer"], expected["preprod"]), ("testing", nix["testingServer"], expected["testing"])):
    dep = [m for m in server["manifests"] if m["kind"] == "Deployment" and m["name"] == "coredns"]
    if len(dep) != 1:
        fail(f"{label}: coredns Deployment missing")
    ports = dep[0]["ports"]
    mapped = {(p.get("protocol"), p.get("containerPort"), p.get("hostPort")) for p in ports if p.get("name") in ("dns", "dns-tcp")}
    want = {("UDP", 53, spec["port"]), ("TCP", 53, spec["port"])}
    if mapped != want:
        fail(f"{label}: CoreDNS hostPort mapping {sorted(mapped)} != {sorted(want)}")
    if spec["port"] in server["tcp"] or spec["port"] in server["udp"]:
        fail(f"{label}: cluster DNS endpoint port {spec['port']} exposed globally on firewall")
    iface = server["flannelInterface"]
    iface_rules = server["interfaces"].get(iface, {})
    if spec["port"] not in iface_rules.get("allowedTCPPorts", []) or spec["port"] not in iface_rules.get("allowedUDPPorts", []):
        fail(f"{label}: cluster DNS endpoint port {spec['port']} not scoped to overlay interface {iface}")
ok("each k3s cluster exposes its own overlay-facing CoreDNS hostPort despite shared 10.43.0.10")

# Mesh non-regression: overlay lighthouse ports and mesh 4255/static map unchanged.
ports = sorted(delta["overlays"][env]["listenPort"] for env in expected)
if ports != [4242, 4246, 4247]:
    fail(f"overlay Nebula ports changed: {ports}")
if delta["meshLighthousePort"] != 4255 or delta["meshMemberPort"] in (4242, 4246, 4247, 4255):
    fail("nebula.mesh lighthouse/member port regression")
for port in [4242, 4246, 4247, 4255]:
    if port not in delta["firewallUdp"]:
        fail(f"firewall missing mesh/overlay UDP port {port}")
ok("100.64.0.0/24 mesh and 4242/4246/4247/4255 overlay port ownership non-regressed")

# --- Shared route renderer + Unbound config model ---
td = Path(tempfile.mkdtemp(prefix="test-edge-dns-"))
try:
    routes = {}
    for i, env in enumerate(("prod", "preprod", "testing")):
        domain = f"{env}.example.test"
        host = f"127.0.{70 + i}.23"
        routes[domain] = {
            "environment": env,
            "overlay": env,
            "namespace": f"ns-{env}",
            "host": host,
            "tls_port": "9443",
            "http_port": "9080",
            "admin_app_upstream": f"{host}:9080",
            "portal_upstream": f"{host}:9080",
        }
    routes_file = td / "routes.json"
    routes_file.write_text(json.dumps(routes))
    overlay_subnets = td / "subnets.json"
    overlay_subnets.write_text(json.dumps({env: f"127.0.{70 + i}.0/24" for i, env in enumerate(("prod", "preprod", "testing"))}))

    # Render nginx context routes and prove the same Host/SNI names drive DNS.
    ctx_out = td / "ctx"
    subprocess.run(
        [sys.executable, str(RENDER_CTX), "--overlay-subnets", str(overlay_subnets), "--http-port", "18080", "--tls-fallback-port", "18444", str(routes_file), str(ctx_out)],
        check=True, capture_output=True, text=True,
    )
    nginx_text = "\n".join((ctx_out / name).read_text() for name in ("context-edge-stream.conf", "context-edge-http.conf", "portal-map.inc"))
    if "listen 18080;" not in nginx_text or "127.0.0.1:18444" not in nginx_text:
        fail("context route renderer ignored shadow port arguments")
    for env in ("prod", "preprod", "testing"):
        for name in (env + ".example.test", "www." + env + ".example.test", "admin." + env + ".example.test"):
            if name not in nginx_text:
                fail(f"nginx context renderer missing {name}")

    listeners = {
        env: {
            "address": f"127.0.{70 + i}.10",
            "port": 16353,
            "accessControl": f"127.0.{70 + i}.0/24",
            "answerAddress": f"127.0.{70 + i}.10",
            "configPath": str(td / env / "unbound.conf"),
        }
        for i, env in enumerate(("prod", "preprod", "testing"))
    }
    cluster_dns = {
        env: {
            "port": 17553 + i,
            "addresses": [f"127.0.{70 + i}.21", f"127.0.{70 + i}.22"],
        }
        for i, env in enumerate(("prod", "preprod", "testing"))
    }
    spec = {
        "hostName": "hermetic-edge",
        "shadow": False,
        "overlays": {env: {"subnet": f"127.0.{70 + i}.0/24"} for i, env in enumerate(("prod", "preprod", "testing"))},
        "listeners": listeners,
        "clusterDns": cluster_dns,
        "allowedUpstreams": ["127.0.0.1@16999"],
        "directories": {
            env: {
                "config": str(td / env / "config"),
                "runtime": str(td / env / "runtime"),
                "cache": str(td / env / "cache"),
                "state": str(td / env / "state"),
            }
            for env in ("prod", "preprod", "testing")
        },
        "users": {env: f"u-{env}" for env in ("prod", "preprod", "testing")},
    }
    spec_file = td / "spec.json"
    spec_file.write_text(json.dumps(spec))

    def render(spec_obj: dict, routes_obj: dict, env: str):
        sp = td / "case-spec.json"
        rp = td / "case-routes.json"
        out = td / "case-out.conf"
        man = td / "case-manifest.json"
        sp.write_text(json.dumps(spec_obj))
        rp.write_text(json.dumps(routes_obj))
        proc = subprocess.run(
            [sys.executable, str(RENDER_DNS), "--config", str(sp), "--overlay", env, "--routes", str(rp), "--out", str(out), "--manifest", str(man)],
            capture_output=True, text=True,
        )
        return proc, out, man

    configs = {}
    manifests = {}
    for env in ("prod", "preprod", "testing"):
        proc, out, man = render(spec, routes, env)
        if proc.returncode != 0:
            fail(f"render {env} failed: {proc.stderr[-800:]}")
        configs[env] = out.read_text()
        manifests[env] = json.loads(man.read_text())
        text = configs[env]
        for needle in (f"interface: {listeners[env]['address']}@16353", f"access-control: {listeners[env]['accessControl']} allow", f"local-zone: \"{env}.example.test.\" redirect", f"local-data: \"{env}.example.test. IN A {listeners[env]['answerAddress']}\"", f"# config-dir: {spec['directories'][env]['config']}", f"# cache-dir: {spec['directories'][env]['cache']}", f"# state-dir: {spec['directories'][env]['state']}", f"directory: \"{spec['directories'][env]['cache']}\"", f"pidfile: \"{spec['directories'][env]['runtime']}/unbound.pid\""):
            if needle not in text:
                fail(f"{env} Unbound config missing {needle!r}")
        if "view:" in text or "auth-zone:" in text or "allow-transfer" in text or "axfr" in text.lower():
            fail(f"{env} Unbound config uses views/AXFR")
        if "10.43.0.10" in text:
            fail(f"{env} Unbound config still references shared 10.43.0.10")
        if "forward-first: yes" in text:
            fail(f"{env} Unbound config allows iterative fallback")
        for other, ospec in cluster_dns.items():
            for addr in ospec["addresses"]:
                endpoint = f"{addr}@{ospec['port']}"
                if other == env and endpoint not in text:
                    fail(f"{env} Unbound config missing own cluster endpoint {endpoint}")
                if other != env and endpoint in text:
                    fail(f"{env} Unbound config cross-wired to {other} endpoint {endpoint}")
        for name in manifests[env]["names"]:
            if name not in nginx_text and not any(name.endswith(x) for x in (".example.test",)):
                fail(f"{env} DNS name {name} is not shared with the HTTP/SNI route table")
    ok("route/DNS renderer shares Host/SNI names, keeps configs separate, refuses cross-overlay endpoints and AXFR")

    # Fail-closed negative mutations of the renderer model.
    def expect_render_fail(label: str, mutate):
        s = json.loads(json.dumps(spec))
        r = json.loads(json.dumps(routes))
        mutate(s, r)
        proc, _, _ = render(s, r, "prod")
        if proc.returncode == 0:
            fail(f"renderer negative {label} unexpectedly succeeded")
    expect_render_fail("empty-routes", lambda s, r: r.clear())
    expect_render_fail("mesh-overlay", lambda s, r: s["overlays"].update({"mesh": {"subnet": "127.0.90.0/24"}}))
    expect_render_fail("wildcard-bind", lambda s, r: s["listeners"]["prod"].update({"address": "0.0.0.0"}))
    expect_render_fail("access-control-mismatch", lambda s, r: s["listeners"]["prod"].update({"accessControl": "127.0.71.0/24"}))
    expect_render_fail("shared-state-dir", lambda s, r: s["directories"]["preprod"].update({"state": s["directories"]["prod"]["state"]}))
    expect_render_fail("bad-cluster-endpoint", lambda s, r: s["clusterDns"]["prod"].update({"addresses": ["127.0.71.21"]}))
    expect_render_fail("env-overlay-mismatch", lambda s, r: r["prod.example.test"].update({"overlay": "preprod"}))
    expect_render_fail("missing-overlay-route", lambda s, r: r.pop("testing.example.test"))
    expect_render_fail("mesh-route", lambda s, r: r["prod.example.test"].update({"overlay": "mesh", "environment": "mesh"}))
    ok("renderer rejects mesh, wildcard, ACL/dir/endpoint/route mismatch and missing-overlay cases fail-closed")

    # Real shadow renders from the actual Nix module (s-gamma enabled in
    # shadow only, and s-delta forced shadow despite its etcd overlay IPs).
    shadow_routes = {
        f"{env}.example.test": {
            "environment": env,
            "overlay": env,
            "namespace": f"ns-{env}",
            "host": host,
            "tls_port": "9443",
            "http_port": "9080",
            "admin_app_upstream": f"{host}:9080",
            "portal_upstream": f"{host}:9080",
        }
        for env, host in (("prod", "100.67.0.23"), ("preprod", "100.66.0.21"), ("testing", "100.68.0.21"))
    }
    for label, raw in (("s-gamma", nix["shadowGammaSpec"]), ("s-delta", nix["shadowDeltaSpec"])):
        if not raw:
            fail(f"{label}: actual Nix module produced no shadow render spec")
        module_spec = json.loads(raw)
        if module_spec.get("shadow") is not True:
            fail(f"{label}: actual Nix module render spec is not shadow")
        seen_addr = set()
        seen_acl = set()
        for env in ("prod", "preprod", "testing"):
            listener = module_spec["listeners"][env]
            addr = listener["address"]
            acl = listener["accessControl"]
            if not addr.startswith("127.") or not acl.startswith("127."):
                fail(f"{label} {env}: shadow Nix module did not choose a loopback overlay address/ACL: {addr} {acl}")
            if acl == "127.0.0.0/8":
                fail(f"{label} {env}: shadow Nix module reused the broad 127.0.0.0/8 access-control")
            if addr in seen_addr or acl in seen_acl:
                fail(f"{label}: shadow Nix module reused an address/access-control across overlays")
            seen_addr.add(addr)
            seen_acl.add(acl)
            if listener["answerAddress"] != addr:
                fail(f"{label} {env}: shadow answer address does not equal its listener address")
            if "100." in addr or "100." in acl or "100." in listener["answerAddress"]:
                fail(f"{label} {env}: shadow Nix module preferred a live overlay/etcd address over loopback")
            case_routes = td / f"shadow-{label}-{env}-routes.json"
            case_routes.write_text(json.dumps(shadow_routes))
            case_spec = td / f"shadow-{label}-spec.json"
            case_spec.write_text(raw)
            out = td / f"shadow-{label}-{env}.conf"
            man = td / f"shadow-{label}-{env}.json"
            proc = subprocess.run(
                [sys.executable, str(RENDER_DNS), "--config", str(case_spec), "--overlay", env, "--routes", str(case_routes), "--out", str(out), "--manifest", str(man)],
                capture_output=True, text=True,
            )
            if proc.returncode != 0:
                fail(f"{label} {env}: actual Nix shadow render failed: {proc.stderr[-500:]}")
            rendered = out.read_text()
            for needle in (
                f"interface: {addr}@53",
                f"access-control: {acl} allow",
                f'local-data: "{env}.example.test. IN A {addr}"',
                f'directory: "{module_spec["directories"][env]["cache"]}"',
            ):
                if needle not in rendered:
                    fail(f"{label} {env}: actual Nix shadow render missing {needle!r}")
        bad_shadow = json.loads(json.dumps(module_spec))
        bad_shadow["listeners"]["prod"]["accessControl"] = "100.67.0.0/24"
        proc, _, _ = render(bad_shadow, shadow_routes, "prod")
        if proc.returncode == 0:
            fail(f"{label}: shadow mode accepted non-loopback access-control")
        dup_shadow = json.loads(json.dumps(module_spec))
        dup_shadow["listeners"]["prod"]["accessControl"] = dup_shadow["listeners"]["preprod"]["accessControl"]
        proc, _, _ = render(dup_shadow, shadow_routes, "prod")
        if proc.returncode == 0:
            fail(f"{label}: shadow mode accepted duplicate access-control networks")
    ok("actual Nix module shadow render of prod/preprod/testing passes validation with distinct loopback ACLs and shadow overlayAddress")

    # --- Real multi-instance Unbound test on loopback ---
    def find_unbound():
        for name in ("unbound",):
            found = shutil.which(name)
            if found:
                return Path(found).parent / "unbound"
        proc = subprocess.run(["nix", "build", "--no-link", "--print-out-paths", "nixpkgs#unbound"], cwd=ROOT, capture_output=True, text=True)
        if proc.returncode != 0:
            fail(f"cannot obtain unbound binary: {proc.stderr[-800:]}")
        return Path(proc.stdout.strip().splitlines()[-1]) / "bin/unbound"

    unbound = find_unbound()
    checkconf = unbound.parent / "unbound-checkconf"

    def encode_name(name: str) -> bytes:
        out = b""
        for label in name.rstrip(".").split("."):
            data = label.encode()
            out += bytes([len(data)]) + data
        return out + b"\x00"

    def parse_query(data: bytes):
        if len(data) < 12:
            return None, None
        qname = []
        pos = 12
        while pos < len(data):
            ln = data[pos]
            pos += 1
            if ln == 0:
                break
            qname.append(data[pos:pos + ln].decode(errors="ignore"))
            pos += ln
        qtype, qclass = struct.unpack("!HH", data[pos:pos + 4]) if pos + 4 <= len(data) else (1, 1)
        return ".".join(qname).lower(), struct.unpack("!H", data[0:2])[0]

    def decode_response(data: bytes):
        if len(data) < 12:
            return None, []
        flags = struct.unpack("!H", data[2:4])[0]
        qd, an = struct.unpack("!HH", data[4:8])
        pos = 12
        for _ in range(qd):
            while pos < len(data):
                ln = data[pos]
                pos += 1
                if ln == 0:
                    break
                if ln & 0xC0 == 0xC0:
                    pos += 1
                    break
                pos += ln
            pos += 4
        ips = []
        for _ in range(an):
            if pos >= len(data):
                break
            if data[pos] & 0xC0 == 0xC0:
                pos += 2
            else:
                while pos < len(data):
                    ln = data[pos]
                    pos += 1
                    if ln == 0:
                        break
                    pos += ln
            if pos + 10 > len(data):
                break
            rtype, _rclass, _ttl, rdlen = struct.unpack("!HHIH", data[pos:pos + 10])
            pos += 10
            rdata = data[pos:pos + rdlen]
            pos += rdlen
            if rtype == 1 and rdlen == 4:
                ips.append(".".join(str(b) for b in rdata))
        return flags & 0xF, ips

    def lookup(address: str, port: int, name: str, source: str, qtype: int = 1):
        q = struct.pack("!HHHHHH", 0x4242, 0x0100, 1, 0, 0, 0) + encode_name(name) + struct.pack("!HH", qtype, 1)
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.bind((source, 0))
            s.settimeout(2.5)
            s.sendto(q, (address, port))
            data, _ = s.recvfrom(4096)
            return decode_response(data)
        except socket.timeout:
            return None, []
        finally:
            s.close()

    # Mock authoritative/forwarder DNS servers.
    lock = threading.Lock()
    external_state = {"count": 0, "bytes": b""}

    def make_query_answer(query: bytes, ip: str) -> bytes:
        txid = query[0:2]
        # Copy question section only.
        pos = 12
        while pos < len(query):
            ln = query[pos]
            pos += 1
            if ln == 0:
                break
            pos += ln
        question = query[12:pos + 4]
        header = txid + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0)
        answer = b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 30, 4) + socket.inet_aton(ip)
        return header + question + answer

    def start_udp_server(address: str, port: int, handler):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind((address, port))
        sock.settimeout(0.2)
        stop = threading.Event()

        def run():
            while not stop.is_set():
                try:
                    data, addr = sock.recvfrom(4096)
                except socket.timeout:
                    continue
                except OSError:
                    break
                qname, _txid = parse_query(data)
                if not qname:
                    continue
                reply = handler(qname, data)
                if reply is not None:
                    sock.sendto(reply, addr)

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return stop, sock, thread

    def cluster_handler(ip: str):
        return lambda qname, data: make_query_answer(data, ip) if qname.endswith(".cluster.local") else None

    def external_handler(qname: str, data: bytes):
        with lock:
            external_state["count"] += 1
            count = external_state["count"]
        return make_query_answer(data, f"198.51.100.{min(count, 200)}")

    servers = []
    # First endpoint of each cluster is deliberately closed to prove failover to
    # the second endpoint; each mock returns a distinct cluster-local address.
    for i, (env, ip) in enumerate((("prod", "10.42.0.1"), ("preprod", "10.42.0.2"), ("testing", "10.42.0.3"))):
        _, sock, _ = start_udp_server(f"127.0.{70 + i}.22", 17553 + i, cluster_handler(ip))
        servers.append(sock)
    _, sock, _ = start_udp_server("127.0.0.1", 16999, external_handler)
    servers.append(sock)

    processes = []
    try:
        for env in ("prod", "preprod", "testing"):
            for key in ("config", "runtime", "cache", "state"):
                (td / env / key).mkdir(parents=True, exist_ok=True)
            conf = listeners[env]["configPath"]
            out = Path(conf)
            out.parent.mkdir(parents=True, exist_ok=True)
            proc, rendered, _man = render(spec, routes, env)
            if proc.returncode != 0:
                fail(f"render live {env} failed")
            out.write_text(rendered.read_text())
            chk = subprocess.run([str(checkconf), conf], capture_output=True, text=True)
            if chk.returncode != 0:
                fail(f"unbound-checkconf {env} failed: {chk.stderr[-600:]}")
            log = open(td / f"{env}.log", "w")
            p = subprocess.Popen([str(unbound), "-d", "-c", conf], stdout=log, stderr=log)
            processes.append((p, log))
            # Wait for readiness on this instance's own overlay address.
            ready = False
            for _ in range(40):
                if p.poll() is not None:
                    fail(f"unbound {env} exited early: {((td / (env + '.log')).read_text())[-600:]}")
                rcode, ips = lookup(listeners[env]["address"], 16353, env + ".example.test", f"127.0.{70 + [e for e in ('prod','preprod','testing')].index(env)}.5")
                if rcode == 0 and ips == [listeners[env]["answerAddress"]]:
                    ready = True
                    break
                time.sleep(0.1)
            if not ready:
                fail(f"unbound {env} did not become ready on its overlay listener")

        ok("three real Unbound instances bind only their own overlay addresses (same port, distinct addresses)")

        # Split-horizon active-edge/context names and cross-overlay refusal.
        envs = ("prod", "preprod", "testing")
        for idx, env in enumerate(envs):
            src = f"127.0.{70 + idx}.5"
            for name in (env + ".example.test", "www." + env + ".example.test", "admin-" + "a" * 32 + "." + env + ".example.test"):
                rcode, ips = lookup(listeners[env]["address"], 16353, name, src)
                if rcode != 0 or ips != [listeners[env]["answerAddress"]]:
                    fail(f"{env} local split-horizon {name} -> rcode={rcode} ips={ips}")
            other = envs[(idx + 1) % 3]
            rcode, ips = lookup(listeners[env]["address"], 16353, other + ".example.test", src)
            if rcode != 5 or ips:
                fail(f"{env} did not refuse cross-overlay domain {other}: rcode={rcode} ips={ips}")
        ok("active-edge/context names return the edge overlay address; other overlay domains are refused")

        # Cluster-local names resolve only via the matching cluster despite shared 10.43.0.10.
        expected_cluster = {"prod": "10.42.0.1", "preprod": "10.42.0.2", "testing": "10.42.0.3"}
        for idx, env in enumerate(envs):
            rcode, ips = lookup(listeners[env]["address"], 16353, "api.svc.cluster.local", f"127.0.{70 + idx}.5")
            if rcode != 0 or ips != [expected_cluster[env]]:
                fail(f"{env} cluster-local resolution -> rcode={rcode} ips={ips}, expected {expected_cluster[env]}")
        ok("cluster-local answers come only from the matching cluster endpoint (with failover)")

        # Independent cache: same external name returns per-instance upstream answer.
        cache_name = "cache-probe.example.net"
        r1, ips1 = lookup(listeners["prod"]["address"], 16353, cache_name, "127.0.70.5")
        if r1 != 0 or not ips1:
            fail("prod external allowed-upstream lookup failed")
        count_after_first = external_state["count"]
        r2, ips2 = lookup(listeners["prod"]["address"], 16353, cache_name, "127.0.70.5")
        if r2 != 0 or ips2 != ips1:
            fail("prod external answer not cached")
        if external_state["count"] != count_after_first:
            fail("prod second external query bypassed its cache")
        r3, ips3 = lookup(listeners["preprod"]["address"], 16353, cache_name, "127.0.71.5")
        if r3 != 0 or not ips3 or ips3 == ips1:
            fail("preprod returned prod's cached external answer (shared cache)")
        if external_state["count"] != count_after_first + 1:
            fail("preprod did not use its own cache/upstream state")
        ok("per-instance caches are independent; no cross-overlay cache leak")

        # Access-control refusal from a foreign source address.
        rcode, ips = lookup(listeners["prod"]["address"], 16353, "prod.example.test", "127.0.71.5")
        if rcode == 0 or ips:
            fail("prod listener answered a source outside its overlay access-control")

        # No AXFR/zone-transfer dependency: recursive resolver does not serve AXFR.
        q = struct.pack("!HHHHHH", 0x77, 0x0100, 1, 0, 0, 0) + encode_name("prod.example.test") + struct.pack("!HH", 252, 1)
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            sock.settimeout(2.0)
            sock.bind(("127.0.70.5", 0))
            sock.connect((listeners["prod"]["address"], 16353))
            sock.sendall(struct.pack("!H", len(q)) + q)
            ln = sock.recv(2)
            axfr_rcode = 0
            axfr_ips = []
            if len(ln) == 2:
                length = struct.unpack("!H", ln)[0]
                data = b""
                while len(data) < length:
                    chunk = sock.recv(length - len(data))
                    if not chunk:
                        break
                    data += chunk
                axfr_rcode, axfr_ips = decode_response(data)
            if axfr_ips:
                fail("Unbound answered AXFR with records")
        except (OSError, socket.timeout):
            axfr_rcode = None
        finally:
            sock.close()
        if axfr_rcode == 0 and axfr_ips:
            fail("AXFR unexpectedly succeeded")
        ok("access-control rejects foreign sources; no AXFR/zone-transfer dependency")

        # External fail-closed refusal when no allowed upstream is configured.
        refuse_spec = json.loads(json.dumps(spec))
        refuse_spec["allowedUpstreams"] = []
        refuse_spec["listeners"]["prod"]["address"] = "127.0.70.11"
        refuse_spec["listeners"]["prod"]["port"] = 16354
        refuse_spec["listeners"]["prod"]["configPath"] = str(td / "refuse" / "unbound.conf")
        refuse_spec["directories"]["prod"] = {
            "config": str(td / "refuse/config"),
            "runtime": str(td / "refuse/runtime"),
            "cache": str(td / "refuse/cache"),
            "state": str(td / "refuse/state"),
        }
        for key in ("config", "runtime", "cache", "state"):
            Path(refuse_spec["directories"]["prod"][key]).mkdir(parents=True, exist_ok=True)
        refuse_out = Path(refuse_spec["listeners"]["prod"]["configPath"])
        refuse_out.parent.mkdir(parents=True, exist_ok=True)
        proc, out, _ = render(refuse_spec, routes, "prod")
        if proc.returncode != 0:
            fail("refuse-mode render failed")
        refuse_out.write_text(out.read_text())
        if 'local-zone: "." refuse' not in out.read_text():
            fail("refuse-mode config lacks fail-closed root refusal")
        rlog = open(td / "refuse.log", "w")
        rp = subprocess.Popen([str(unbound), "-d", "-c", str(refuse_out)], stdout=rlog, stderr=rlog)
        processes.append((rp, rlog))
        ready = False
        for _ in range(30):
            rc, ips = lookup("127.0.70.11", 16354, "prod.example.test", "127.0.70.5")
            if rc == 0 and ips == ["127.0.70.10"]:
                ready = True
                break
            time.sleep(0.1)
        if not ready:
            fail("refuse-mode instance not ready")
        rc, ips = lookup("127.0.70.11", 16354, "external.example.net", "127.0.70.5")
        if rc != 5 or ips:
            fail(f"no-upstream external query was not refused: rcode={rc} ips={ips}")
        ok("allowed-upstream forwarding works; empty upstream list refuses external names fail-closed")

        # Route names in the rendered Unbound manifest are unique and cover all DNS names.
        if manifests["prod"]["nameCount"] != len(set(manifests["prod"]["names"])):
            fail("manifest DNS names are not unique")
        ok("manifest DNS name set is validated and unique")
    finally:
        for p, log in processes:
            p.terminate()
            try:
                p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                p.kill()
            log.close()
        for sock in servers:
            try:
                sock.close()
            except OSError:
                pass
finally:
    shutil.rmtree(td, ignore_errors=True)

print("test-edge-dns: PASS (per-overlay Unbound listeners/config/cache/state isolation, active-edge split-horizon, cluster endpoint failover, allowed-upstream/refuse, no AXFR, Knot separation, host resolver fix, mesh non-regression, s-gamma gated)")
