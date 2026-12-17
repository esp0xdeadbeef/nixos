#!/usr/bin/env bash
# GAMP-ID: SMT-NIXOS-COBALT-SAT-FIXES-001
# GAMP-SCOPE: software-module-test
#
# Focused NixOS host/specialization regressions found while bringing up the
# cobalt-new SAT: Wi-Fi AP plane anchoring and veth discovery, no host VLAN
# shadowing of the renderer's container-shaped ports, no mkForce in -new
# prefixes, and carrier controls disabled in the container specialization.
set -euo pipefail

repo="${NIXOS_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
nixos_src="${NIXOS_SRC:-$repo}"
out="$(mktemp)"
trap 'rm -f "${out}"' EXIT

# The router-cobalt-new-sat service must invoke the deterministic SAT runner.
if ! grep -q 'run-cobalt-sat\.sh' "${repo}/nixos/virtual-machine/nixos-shell-vm/s-agents/router-bot.nix"; then
  echo "FAIL cobalt-sat-nixos-fixes: router-cobalt-new-sat service is not wired to run-cobalt-sat.sh" >&2
  exit 1
fi

# No lib.mkForce may remain in the touched -new / shared cobalt host modules.
if grep -n 'lib\.mkForce' \
  "${repo}/nixos/server/s-nodus/cobalt-router-new.nix" \
  "${repo}/nixos/server/s-nodus/wifi-ap.nix" \
  "${repo}/nixos/server/s-nodus/cobalt-bridges.nix"; then
  echo "FAIL cobalt-sat-nixos-fixes: lib.mkForce returned to a -new/shared cobalt host module" >&2
  exit 1
fi

NIXOS_SRC="${nixos_src}" nix eval --no-write-lock-file --impure --json --expr '
let
  flake = builtins.getFlake ("path:" + builtins.getEnv "NIXOS_SRC");
  base = flake.nixosConfigurations.s-nodus.config;
  new = base.specialisation.cobalt-router-new.configuration;
  anchorScript = new.systemd.services.ap-plane-anchors.script;
  planeScript = new.systemd.services.ap-planes.script;
  lib = flake.inputs.nixpkgs.lib;
  api = base.local.sNodusWifi.planeAnchors;
  checks = {
    apUnlockAnchored = (api ? ap-unlock) && api.ap-unlock == "access-unlock:unlock";
    baseHasNoAnchorUnit = !(base.systemd.services ? ap-plane-anchors);
    newHasAnchorUnit = new.systemd.services ? ap-plane-anchors;
    newHasRendererOwnedPlanes = lib.hasInfix "renderer_owned_bridges=1" planeScript;
    newAnchorDiscoversHostPeer = lib.hasInfix "@if\\([0-9]" anchorScript;
    newAnchorLinksBridges = lib.hasInfix "link_bridges" anchorScript;
    newDisablesCarrier = new.local.sNodusCarrierControls.enable == false;
    newNoCarrierUnit = !(new.systemd.services ? nixos-shell-wan-router-vms);
    newDisablesHostPhysicalPorts = new.local.sNodusCobaltBridges.managePhysicalPorts == false;
    newDisablesHostVlan30Netdev = new.local.sNodusCobaltBridges.ownVlan30Netdev == false;
    newNoHostEth1 = !(new.systemd.network.networks ? "10-eth1");
    newNoHostMxl = !(new.systemd.network.networks ? "10-mxl_lan0");
    newTrunkBridge = new.local.sNodusWifi.trunkBridge == "br-lan-trunk";
  };
in {
  ok = builtins.all (name: checks.${name}) (builtins.attrNames checks);
  failed = builtins.filter (name: !(checks.${name})) (builtins.attrNames checks);
  inherit checks;
}
' >"${out}"

python3 - "${out}" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
if not d["ok"]:
    print("FAIL cobalt-sat-nixos-fixes: " + ", ".join(d["failed"]), file=sys.stderr)
    print(json.dumps(d["checks"], indent=2), file=sys.stderr)
    raise SystemExit(1)
print("PASS cobalt-sat-nixos-fixes: Wi-Fi anchor discovery/linking, ap-unlock anchor, no -new mkForce, renderer-owned ports, carrier off")
PY
