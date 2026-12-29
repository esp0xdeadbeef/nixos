#!/usr/bin/env bash
#
# Focused NixOS production-host regressions: Wi-Fi AP plane anchoring and veth
# discovery, no host VLAN shadowing of the renderer's container-shaped ports, no
# mkForce in the shared cobalt host modules, and the renderer-owned WAN veth
# attachment (no obsolete local anchor fallback).
set -euo pipefail

repo="${NIXOS_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
nixos_src="${NIXOS_SRC:-$repo}"
out="$(mktemp)"
trap 'rm -f "${out}"' EXIT

# The emulated cobalt-new HAT service/timer must invoke the deterministic HAT
# runner and must not carry the old SAT service/timer wording.
if ! grep -q 'run-cobalt-sat\.sh' "${repo}/nixos/virtual-machine/nixos-shell-vm/s-agents/router-bot.nix"; then
  echo "FAIL cobalt-sat-nixos-fixes: router-cobalt-new-hat service is not wired to run-cobalt-sat.sh" >&2
  exit 1
fi
grep -q 'systemd.services.router-cobalt-new-hat' "${repo}/nixos/virtual-machine/nixos-shell-vm/s-agents/router-bot.nix" \
  || { echo "FAIL cobalt-sat-nixos-fixes: emulated HAT service is not named router-cobalt-new-hat" >&2; exit 1; }
grep -q 'systemd.timers.router-cobalt-new-hat' "${repo}/nixos/virtual-machine/nixos-shell-vm/s-agents/router-bot.nix" \
  || { echo "FAIL cobalt-sat-nixos-fixes: emulated HAT timer is not named router-cobalt-new-hat" >&2; exit 1; }
if grep -q 'router-cobalt-new-sat' "${repo}/nixos/virtual-machine/nixos-shell-vm/s-agents/router-bot.nix"; then
  echo "FAIL cobalt-sat-nixos-fixes: old emulated SAT service/timer name remains in router-bot.nix" >&2
  exit 1
fi
# The renderer owns the WAN veth attachment (FS-770); the obsolete local
# fallback injection service must stay removed (alert-only module).
if grep -q 'systemd.services.wan-anchor' "${repo}/nixos/server/s-nodus/wan-anchor.nix"; then
  echo "FAIL cobalt-sat-nixos-fixes: obsolete local wan-anchor fallback service returned" >&2
  exit 1
fi

# No lib.mkForce may remain in -new router fixtures or shared cobalt host modules.
if grep -n 'lib\.mkForce' \
  "${repo}/nixos/server/s-nodus/cobalt-router.nix" \
  "${repo}/nixos/server/s-nodus/wifi-ap.nix" \
  "${repo}/nixos/server/s-nodus/cobalt-bridges.nix" \
  "${repo}/nixos/virtual-machine/nixos-shell-vm/s-router-neon-new/default.nix"; then
  echo "FAIL cobalt-sat-nixos-fixes: lib.mkForce returned to a -new/shared cobalt or neon host module" >&2
  exit 1
fi

NIXOS_SRC="${nixos_src}" nix eval --no-write-lock-file --impure --json --expr '
let
  flake = builtins.getFlake ("path:" + builtins.getEnv "NIXOS_SRC");
  base = flake.nixosConfigurations.s-nodus.config;
  new = base;
  neonNew = flake.nixosConfigurations.s-router-neon-new.config;
  wanNet = new.systemd.network.networks."40-cor-wan-eca" or {};
  wanWarnings = builtins.filter (
    w: builtins.isString w && lib.hasInfix "CONTAINER_WAN_VETH" w
  ) new.warnings;
  lib = flake.inputs.nixpkgs.lib;
  repo = builtins.getEnv "NIXOS_SRC";
  planeBridges = new.local.sNodusWifi.planeBridges;
  mxl = label: new.systemd.network.networks."10-${label}" or {};
  bridgeOf = label: (mxl label).networkConfig.Bridge or null;
  expectedDeviceSecrets = map (id: "cobalt-device-${id}")
    (builtins.attrNames (import (repo + "/prod-network/prod/cobalt-reservations.nix")));
  actualDeviceSecrets = builtins.filter (n: lib.hasPrefix "cobalt-device-" n)
    (builtins.attrNames new.sops.secrets);
  checks = {
    newNoApPlaneWorkaroundUnits =
      !(new.systemd.services ? ap-planes) && !(new.systemd.services ? ap-plane-anchors);
    newPlaneBridgesBindRendered =
      planeBridges.cobalt-clients == "vlan30"
      && planeBridges.cobalt-clients-vpn == "clients-vpn"
      && planeBridges.cobalt-mgmt == "mgmt"
      && planeBridges.cobalt-unlock == "unlock";
    newTangOnRenderedUnlock = (new.containers.tang.hostBridge or null) == "unlock";
    newNoCarrierUnit = !(new.systemd.services ? nixos-shell-wan-router-vms);
    newNoHostVlan30Netdev = !(new.systemd.network.netdevs ? vlan30);
    newNoHostEth1 = !(new.systemd.network.networks ? "10-eth1");
    newNoHostMxl = !(new.systemd.network.networks ? "10-mxl_lan0");
    newNoHardcodedCobaltBridgeTopology =
      !(new.systemd.network.netdevs ? "10-br-cobalt-lan")
      && !(new.systemd.network.netdevs ? "20-cobalt-lan.30")
      && !(new.systemd.network.netdevs ? "20-cobalt-lan.50")
      && !(new.systemd.network.netdevs ? vlan50)
      && !(new.systemd.network.networks ? "10-br-cobalt-lan")
      && !(new.systemd.network.networks ? "20-cobalt-lan.30")
      && !(new.systemd.network.networks ? "20-cobalt-lan.50")
      && !(new.systemd.network.networks ? "20-vlan50");
    newAccessPortsBindRenderedBridges =
      bridgeOf "mxl_lan1" == "iot"
      && bridgeOf "mxl_lan2" == "iot"
      && bridgeOf "mxl_lan3" == "vlan30"
      && ((new.systemd.network.networks ? "20-mxl_lan0")
        -> ((new.systemd.network.networks."20-mxl_lan0".networkConfig.Bridge or null) == "br-lan-trunk"));
    newNoWifiTrunkBridgeOption = !(new.local.sNodusWifi ? trunkBridge);
    newDeviceSecretsOnlyCobaltReservations = actualDeviceSecrets == expectedDeviceSecrets;
    neonNewHostName = neonNew.networking.hostName == "s-router-neon-new";
    neonNewStateVersion = neonNew.system.stateVersion == "26.05";
    cobaltProdHostName = new.networking.hostName == "s-nodus";
    cobaltProdStateVersion = new.system.stateVersion == "26.05";
    newWanAttachedByRenderer =
      (wanNet.matchConfig.Name or null) == "cor-wan-eca"
      && (wanNet.networkConfig.Bridge or null) == "br-cobalt-wan";
    newNoWanFallbackService = !(new.systemd.services ? wan-anchor);
    newNoWanAnchorWarnings = wanWarnings == [];
  };
in {
  ok = builtins.all (name: checks.${name}) (builtins.attrNames checks);
  failed = builtins.filter (name: !(checks.${name})) (builtins.attrNames checks);
  inherit checks;
  sopsFiles = map (n: toString new.sops.secrets.${n}.sopsFile) (builtins.attrNames new.sops.secrets);
}
' >"${out}"

# Site FS-140 / platform FS-660, FS-982: the emulated cobalt SAT Wi-Fi fixture
# must emit the current cobalt-wifi secret schema read by the rendered AP and
# client modules (.generations.SEED.<plane>.psk), with valid WPA passphrases.
# Evaluate the fixture module's real wifi-test-secret script, run it against a
# private temp path, and read it back with the same yq expressions the AP uses.
wifi_script="${out}.wifi-secret.sh"
wifi_dir="$(mktemp -d)"
trap 'rm -rf "${out}" "${wifi_script}" "${wifi_dir}"' EXIT
NIXOS_SRC="${nixos_src}" nix eval --no-write-lock-file --impure --raw --expr '
let
  repo = builtins.getEnv "NIXOS_SRC";
  flake = builtins.getFlake ("path:" + repo);
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
  lib = pkgs.lib;
  fixture = import (repo + "/prod-network/testing/cobalt-sat-fixture.nix") {
    config = { };
    inherit lib pkgs;
  };
in fixture.systemd.services.wifi-test-secret.script
' >"${wifi_script}"
sed "s#/run/secrets#${wifi_dir}#g" "${wifi_script}" > "${wifi_script}.run"
bash "${wifi_script}.run"
yq_bin="$(NIXOS_SRC="${nixos_src}" nix eval --no-write-lock-file --impure --raw --expr '
let
  flake = builtins.getFlake ("path:" + builtins.getEnv "NIXOS_SRC");
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
in toString pkgs.yq-go
')"
yq_bin="${yq_bin}/bin/yq"
[[ -x "${yq_bin}" ]] || { echo "FAIL cobalt-sat-nixos-fixes: cannot resolve yq to validate wifi secret schema" >&2; exit 1; }
wifi_secret="${wifi_dir}/cobalt-wifi"
seed="$(${yq_bin} -r '.generations.SEED.seed' "${wifi_secret}")"
if [[ -z "${seed}" || "${seed}" == "null" ]]; then
  echo "FAIL cobalt-sat-nixos-fixes: emulated cobalt-wifi secret lacks generations.SEED.seed" >&2
  exit 1
fi
for plane in cobalt-clients cobalt-clients-vpn cobalt-mgmt cobalt-unlock; do
  psk="$(${yq_bin} -r ".generations.SEED[\"${plane}\"].psk" "${wifi_secret}")"
  if [[ -z "${psk}" || "${psk}" == "null" || ${#psk} -lt 8 || ${#psk} -gt 63 ]]; then
    echo "FAIL cobalt-sat-nixos-fixes: emulated cobalt-wifi secret has no valid 8..63 char PSK at generations.SEED.${plane}.psk" >&2
    exit 1
  fi
done

python3 - "${out}" "${repo}" <<'PY'
import json, pathlib, re, sys
d = json.load(open(sys.argv[1]))
repo = pathlib.Path(sys.argv[2])
# Site FS-030/FS-140, platform FS-970: the production secrets must be readable by
# the active s-nodus key anchor in .sops.yaml (the same source
# scripts/check-sops-recipients.sh rotates), not a stale script constant.
sops_yaml = (repo / ".sops.yaml").read_text()
m = re.search(r'^\s*-\s*&s-nodus\s+(age1\S+)\s*$', sops_yaml, re.M)
if not m:
    raise SystemExit("FAIL cobalt-sat-nixos-fixes: .sops.yaml has no active s-nodus age anchor")
key = m.group(1)
bad_recipient = []
for path in d.get("sopsFiles", []):
    mo = re.match(r'^/nix/store/[0-9a-z]{32}-[^/]+/(.*)$', path)
    rel = mo.group(1) if mo else path
    f = repo / rel
    if not f.is_file() or key not in f.read_text():
        bad_recipient.append(rel)
if bad_recipient:
    print("FAIL cobalt-sat-nixos-fixes: trial-materialized sops secret lacks the current s-nodus recipient: " + ", ".join(sorted(bad_recipient)), file=sys.stderr)
    raise SystemExit(1)
if not d["ok"]:
    print("FAIL cobalt-sat-nixos-fixes: " + ", ".join(d["failed"]), file=sys.stderr)
    print(json.dumps(d["checks"], indent=2), file=sys.stderr)
    raise SystemExit(1)
print("PASS cobalt-sat-nixos-fixes: emulated HAT service/timer naming, Wi-Fi bindings on rendered bridges, no host AP/bridge workaround units, no -new mkForce, preserved hostName/stateVersion, renderer-owned WAN veth attachment without obsolete fallback, access ports bound to rendered iot/vlan30 and trunk, no hardcoded br-cobalt-lan topology, trial sops manifest cobalt-only and readable by s-nodus, emulated Wi-Fi secret schema/PSKs valid")
PY
