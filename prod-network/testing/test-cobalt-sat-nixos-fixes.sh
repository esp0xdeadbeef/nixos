#!/usr/bin/env bash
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
  repo = builtins.getEnv "NIXOS_SRC";
  api = base.local.sNodusWifi.planeAnchors;
  expectedDeviceSecrets = map (id: "cobalt-device-${id}")
    (builtins.attrNames (import (repo + "/prod-network/testing/cobalt-reservations.nix")));
  actualDeviceSecrets = builtins.filter (n: lib.hasPrefix "cobalt-device-" n)
    (builtins.attrNames new.sops.secrets);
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
    newDeviceSecretsOnlyCobaltReservations = actualDeviceSecrets == expectedDeviceSecrets;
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
script = (repo / "scripts/check-sops-recipients.sh").read_text()
m = re.search(r'^S_NODUS_KEY="([^"]+)"$', script, re.M)
if not m:
    raise SystemExit("FAIL cobalt-sat-nixos-fixes: scripts/check-sops-recipients.sh has no S_NODUS_KEY")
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
print("PASS cobalt-sat-nixos-fixes: Wi-Fi anchor discovery/linking, ap-unlock anchor, no -new mkForce, renderer-owned ports, carrier off, trial sops manifest cobalt-only and readable by s-nodus, emulated Wi-Fi secret schema/PSKs valid")
PY
