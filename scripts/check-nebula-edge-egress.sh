#!/usr/bin/env bash
# Hermetic eval checks for the per-zone `edgeEgress` option on
# `local.network.nebula-clusters` and the derived edge NAT/MASQUERADE rules.
#
# Covers:
#   (a) all zones off (edgeEgress=false)  -> no edge MASQUERADE rules;
#   (b) preprod edgeEgress=true           -> nebula.preprod rules derived from
#                                            the registry tunDevice;
#   (c) prod edgeEgress=true              -> evaluation rejected (assertion).
# Never prints secret values or decrypts SOPS documents.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

python3 - <<'PY'
import json
import subprocess
import tempfile
from pathlib import Path

ROOT = Path.cwd()
MASQ_PORTS = "25,465,587,993,143"


def fail(msg):
    raise SystemExit(f"check-nebula-edge-egress: FAIL: {msg}")


def nix_eval(expr):
    proc = subprocess.run(
        ["nix", "eval", "--impure", "--no-write-lock-file", "--json", "--expr", expr],
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    return proc.returncode, proc.stdout, proc.stderr


# Hermetic module-system eval: only the nebula-clusters registry, the
# nebula-cluster owner module and the edge-egress profile, with a minimal
# NixOS-like option surface so no host or secret is touched.
def mk_eval(overlay):
    return f'''
      let
        flake = builtins.getFlake (toString {ROOT});
        lib = flake.inputs.nixpkgs.lib;
        profiles = flake.outputs.profiles;
        relativeRepo = {{
          module = rel: {ROOT} + "/${{rel}}";
          sourcePath = rel: {ROOT} + "/${{rel}}";
        }};
        eval = lib.evalModules {{
          specialArgs = {{ inherit lib profiles relativeRepo; }};
          modules = [
            (import {ROOT}/scripts/nebula-edge-egress-test-module.nix {{ inherit lib; }})
            {ROOT}/profiles/nixos/network/nebula-cluster.nix
            {ROOT}/profiles/nixos/network/edge-egress.nix
            ({overlay})
          ];
        }};
        edge = builtins.filter (a: a.message or "" != "" && (lib.hasInfix "edgeEgress" a.message || lib.hasInfix "prodOffline" a.message)) eval.config.assertions;
      in {{
        internalInterfaces = eval.config.networking.nat.internalInterfaces;
        extraCommands = eval.config.networking.firewall.extraCommands;
        edgeEgress = builtins.mapAttrs (_: v: v.edgeEgress) eval.config.local.network.nebula-clusters;
        edgeAssertions = map (a: {{ inherit (a) assertion message; }}) edge;
      }}'''


def eval_edge(label, overlay):
    code, out, err = nix_eval(mk_eval(overlay))
    if code != 0:
        fail(f"{label}: eval unexpectedly failed: {err.strip()[-800:]}")
    return json.loads(out)


# (a) all zones off -> no MASQUERADE rules, no internal interfaces.
off = eval_edge("all-off", '''
  {
    local.network.nebula-clusters.preprod.enable = true;
    local.network.nebula-clusters.prod.enable = true;
    local.network.nebula-clusters.testing.enable = true;
  }''')
if off["internalInterfaces"] != []:
    fail(f"all-off internalInterfaces = {off['internalInterfaces']}")
if "MASQUERADE" in off["extraCommands"]:
    fail("all-off still renders MASQUERADE rules")
if off["extraCommands"].strip() != "":
    fail("all-off rendered firewall extraCommands")

# (b) preprod edgeEgress=true -> rules derived from nebula.preprod tunDevice.
pre = eval_edge("preprod", '''
  {
    local.network.nebula-clusters.preprod.enable = true;
    local.network.nebula-clusters.preprod.edgeEgress = true;
    local.network.nebula-clusters.prod.enable = true;
    local.network.nebula-clusters.testing.enable = true;
  }''')
if pre["internalInterfaces"] != ["nebula.preprod"]:
    fail(f"preprod internalInterfaces = {pre['internalInterfaces']}")
extra = pre["extraCommands"]
for needle in [
    f"-o nebula.preprod -p tcp -m multiport --dports {MASQ_PORTS} -j MASQUERADE",
    "-o nebula.preprod -p udp --dport 5353 -j MASQUERADE",
    "-o nebula.preprod -p tcp --dport 5353 -j MASQUERADE",
]:
    if needle not in extra:
        fail(f"preprod enabled missing MASQUERADE rule: {needle}")
if "nebula.prod" in extra or "nebula.testing" in extra:
    fail("non-enabled zones leaked into MASQUERADE rules")

# (c) prod edgeEgress=true -> rejected by the URS-83 assertion.
prod = eval_edge("prod", '''
  {
    local.network.nebula-clusters.prod.enable = true;
    local.network.nebula-clusters.prod.edgeEgress = true;
  }''')
if not prod["edgeAssertions"]:
    fail("prod edgeEgress produced no rejection assertion")
if any(a["assertion"] for a in prod["edgeAssertions"]):
    fail(f"prod edgeEgress assertion unexpectedly holds: {prod['edgeAssertions']}")
if not any("prodOffline" in a["message"] for a in prod["edgeAssertions"]):
    fail(f"prod edgeEgress message does not cite URS-83/prodOffline: {prod['edgeAssertions']}")

print("check-nebula-edge-egress: PASS (all-off -> no masquerade; preprod -> nebula.preprod rules; prod -> rejected)")
PY
