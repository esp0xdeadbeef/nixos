#!/usr/bin/env python3
"""Probe the renderer upstream contract: canonical realization content and the
equal-cost-multipath member set.

FS-161/FS-168/FS-169/FS-315/FS-481/FS-483. Builds the real dual-wan bundle with
`equal-cost-multipath` + `liveness` behaviors on the two access nodes (same
shape as network-renderer-nixos/tests/test_ecmp_bfd_contract.sh) through the
sibling network-labs fixture helper, then reports:

  * whether the producer's validated bundle carries the canonical collections
    and the normalized multipath/liveness member set (`canonicalRoutes` rows
    with `facts.multipath.authority`), and
  * whether the peer network-renderer-containerlab-linux-backend maps it: the
    solver projection's interface routes carry the multipath rows, but the
    static-route path (`linux_routes._render_default_routes`) emits none because
    `_has_explicit_multipath_authority` is a stub that returns False and skips
    `policyOnly` rows.

Exits 0 always (it is a probe, not a gate); prints a JSON summary. Run it from
a workspace with the sibling `network-*` checkouts present.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

WORKSPACE = Path(os.environ.get("NETWORK_WORKSPACE", Path.home() / "github")).resolve()
LABS = WORKSPACE / "network-labs"
CLAB = WORKSPACE / "network-renderer-containerlab-linux-backend"


def build_ecmp_bundle(workdir: Path) -> Path:
    example = workdir / "example"
    example.mkdir(parents=True, exist_ok=True)
    dual = LABS / "examples" / "dual-wan"
    (example / "inventory-nixos.nix").write_text((dual / "inventory-nixos.nix").read_text())
    (example / "intent.nix").write_text(
        f"""let
  base = (import {dual}/intent.nix).esp0xdeadbeef.site-a;
  withBehaviors = name:
    base.topology.nodes.${{name}} // {{
      behaviors = [ "liveness" "equal-cost-multipath" ];
    }};
in
{{
  esp0xdeadbeef.site-a = base // {{
    communicationContract = base.communicationContract // {{
      trafficTypes = base.communicationContract.trafficTypes ++ [
        {{ name = "bfd"; match = [ {{ proto = "udp"; dports = [ 3784 ]; family = "any"; }} ]; }}
      ];
    }};
    topology = base.topology // {{
      nodes = base.topology.nodes // {{
        s-router-access-adm = withBehaviors "s-router-access-adm";
        s-router-access-mgmt = withBehaviors "s-router-access-mgmt";
      }};
    }};
  }};
}}
"""
    )
    bundle = workdir / "bundle.json"
    script = (
        f'source "{LABS}/tests/lib/model-fixture.sh"\n'
        f'build_example_bundle "{example}" "{bundle}"\n'
    )
    subprocess.run(["bash", "-c", script], check=True)
    return bundle


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="renderer-upstream-probe.") as tmp:
        workdir = Path(tmp)
        bundle = build_ecmp_bundle(workdir)
        data = json.loads(bundle.read_text())
        canonical = data.get("canonical", {})
        routes = canonical.get("canonicalRoutes", [])
        multipath = [
            r for r in routes
            if isinstance((r.get("facts") or {}).get("multipath"), dict)
            and (r.get("facts") or {})["multipath"].get("authority")
        ]
        liveness = [
            r for r in routes
            if ((r.get("facts") or {}).get("liveness") or {}).get("required") is True
        ]
        producer = {
            "collections": sorted(canonical.keys()),
            "canonicalRoutes": len(routes),
            "multipathMembers": len(multipath),
            "multipathTables": sorted({r.get("tableId") for r in multipath}),
            "multipathGateways": sorted({r.get("gateway") for r in multipath}),
            "livenessMembers": len(liveness),
        }

        clab_probe = subprocess.run(
            [sys.executable, "-c", """
import json, sys
sys.path.insert(0, sys.argv[1])
from clabgen.cpm_solver import control_plane_model_to_solver_json
from clabgen.canonical_bundle import control_plane_envelope
from clabgen.s88.CM.linux_routes import (
    _render_default_routes, _render_static_routes, _has_explicit_multipath_authority,
)
bundle = json.load(open(sys.argv[2]))
sj = control_plane_model_to_solver_json(control_plane_envelope(bundle))
node = sj['enterprise']['esp0xdeadbeef']['site']['site-a']['nodes']['s-router-upstream-selector']
eth_map = {k: 'eth%d' % i for i, k in enumerate(sorted(node['interfaces']))}
carried = sum(
    len([r for r in (iface.get('routes') or {}).get('ipv4', []) if r.get('multipath')])
    for iface in node['interfaces'].values()
)
defaults = _render_default_routes(node, eth_map)
static = _render_static_routes(node, eth_map)
print(json.dumps({
    'solverCarriesMultipathRows': carried,
    'defaultRoutesEmitted': len(defaults),
    'staticRouteTables': sorted({c.split('table ')[1].split()[0] for c in static if 'table ' in c}),
    'multipathAuthorityStub': _has_explicit_multipath_authority({}, '0.0.0.0/0'),
}))
""", str(CLAB), str(bundle)],
            capture_output=True, text=True, cwd=CLAB,
        )
        clab = json.loads(clab_probe.stdout) if clab_probe.returncode == 0 else {
            "error": clab_probe.stderr.strip().splitlines()[-1] if clab_probe.stderr else "probe failed"
        }

        generator_probe = subprocess.run(
            ["nix", "run", "--extra-experimental-features", "nix-command flakes",
             "--no-write-lock-file", f"path:{CLAB}#generate-clab-config", "--",
             str(bundle), str(workdir / "fabric.yml"), str(workdir / "bridges.nix")],
            capture_output=True, text=True, cwd=CLAB,
        )
        generator = {
            "ok": generator_probe.returncode == 0,
            "lastErrorLine": (generator_probe.stderr.strip().splitlines() or [""])[-1],
        }

        print(json.dumps({"producer": producer, "clab": clab, "clabGenerator": generator}, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
