#!/usr/bin/env bash
# Verify the s-qnap-node k3s/Nebula join contract and isolation boundary.
# Eval-only by default; never decrypts SOPS or prints secret values.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

cfg=$(nix eval --no-write-lock-file --json \
  .#nixosConfigurations.s-qnap-node-cross-x86_64.config --apply '
  c: {
    hostName = c.networking.hostName;
    hostPlatform = c.nixpkgs.hostPlatform.system;
    buildPlatform = c.nixpkgs.buildPlatform.system;
    lxd = {
      enable = c.local.lxdNode.enable;
      shareMount = c.local.lxdNode.shareMount;
      updatesDir = c.local.lxdNode.updatesDir;
      stateDir = c.local.lxdNode.stateDir;
      credentialsDir = c.local.lxdNode.credentialsDir;
    };
    role = c.local.k3s.role;
    etcdCluster = c.local.k3s.etcdCluster;
    serverAddr = c.local.k3s.serverAddr;
    tokenFile = c.local.k3s.tokenFile;
    flannel = c.local.k3s.flannelInterface;
    nebulaService = c.local.k3s.nebulaService;
    nodeName = c.local.k3s.nodeName;
    persistRoot = c.local.k3s.persistRoot;
    stateRoot = c.local.k3s.stateRoot;
    storageNode = c.local.k3s.storageNode;
    servicesK3s = {
      enable = c.services.k3s.enable;
      role = c.services.k3s.role;
      serverAddr = c.services.k3s.serverAddr;
      tokenFile = c.services.k3s.tokenFile;
      nodeName = c.services.k3s.nodeName;
      nodeIP = c.services.k3s.nodeIP;
    };
    mounts = map (m: { what = m.what; where = m.where; }) c.systemd.mounts;
    k3sRequires = c.systemd.services.k3s.unitConfig.RequiresMountsFor;
    preflightScript = c.systemd.services.k3s-secret-preflight.script;
    preflightRequires = c.systemd.services.k3s-secret-preflight.unitConfig.RequiresMountsFor;
    nebula = {
      enable = c.local.network.nebula-clusters.testing.enable;
      isLighthouse = c.local.network.nebula-clusters.testing.isLighthouse;
      listenPort = c.local.network.nebula-clusters.testing.listenPort;
      sopsFile = c.local.network.nebula-clusters.testing.sopsFile;
      runtimeFiles = c.local.network.nebula-clusters.testing.runtimeFiles;
    };
    nebulaServiceUnit = {
      execStartPre = c.systemd.services.nebula-testing.serviceConfig.ExecStartPre;
      execStart = c.systemd.services.nebula-testing.serviceConfig.ExecStart;
      requires = c.systemd.services.nebula-testing.unitConfig.RequiresMountsFor;
      before = c.systemd.services.nebula-testing.before;
    };
    k3sPackageVersion = c.services.k3s.package.version;
    kubeletCgroupDriver = c.services.k3s.extraKubeletConfig.cgroupDriver or null;
    sopsSecrets = if c ? sops then builtins.attrNames c.sops.secrets else [];
    sopsTemplates = if c ? sops then builtins.attrNames c.sops.templates else [];
    firewallTcp = c.networking.firewall.allowedTCPPorts;
    firewallUdp = c.networking.firewall.allowedUDPPorts;
    trusted = c.networking.firewall.trustedInterfaces;
    services = builtins.attrNames c.systemd.services;
    timers = builtins.attrNames c.systemd.timers;
    rootKeys = c.users.users.root.openssh.authorizedKeys.keys;
    hasLxdUpdate = c ? system && c.system.build ? lxdNodeUpdateSystem;
    hasLxcImage = c ? system && c.system.build ? images && c.system.build.images ? lxc;
  }' 2>/dev/null)

QNAP_CFG="$cfg" python3 - <<'PY'
import json
import os
import re
from pathlib import Path

d = json.loads(os.environ["QNAP_CFG"])
root = Path.cwd()


def fail(msg):
    raise SystemExit(f"check-qnap-node-k3s-join: FAIL: {msg}")


if d["hostName"] != "s-qnap-node":
    fail(f"unexpected hostName {d['hostName']!r}")
if d["hostPlatform"] != "aarch64-linux" or d["buildPlatform"] != "x86_64-linux":
    fail(f"wrong cross platforms host={d['hostPlatform']} build={d['buildPlatform']}")

lxd = d["lxd"]
if not lxd["enable"]:
    fail("local.lxdNode is not enabled")
if lxd["shareMount"] != "/mnt/qnap-node":
    fail(f"unexpected share mount {lxd['shareMount']!r}")
if lxd["updatesDir"] != "/mnt/qnap-node/updates":
    fail(f"unexpected updates dir {lxd['updatesDir']!r}")
if lxd["credentialsDir"] != "/mnt/qnap-node/credentials":
    fail(f"credentials must live on the qnap-node share, got {lxd['credentialsDir']!r}")
if not d["hasLxdUpdate"] or not d["hasLxcImage"]:
    fail("LXD image or update-system build output missing")

if d["role"] != "agent" or d["servicesK3s"]["role"] != "agent":
    fail(f"s-qnap-node must be a k3s agent, got {d['role']}/{d['servicesK3s']['role']}")
if d["etcdCluster"] != "testing":
    fail(f"selected cluster must be testing, got {d['etcdCluster']!r}")
if d["serverAddr"] != "https://100.68.0.21:6443":
    fail(f"unexpected testing API server {d['serverAddr']!r}")
if d["flannel"] != "nebula.testing":
    fail(f"flannel interface must be nebula.testing, got {d['flannel']!r}")
if d["nebulaService"] != "nebula-testing.service":
    fail(f"unexpected nebulaService {d['nebulaService']!r}")
if d["nodeName"] != "s-qnap-node":
    fail(f"unexpected node name {d['nodeName']!r}")
if d["storageNode"]:
    fail("s-qnap-node must not be a Longhorn storage node")
if d["servicesK3s"] != {
    "enable": True,
    "role": "agent",
    "serverAddr": "https://100.68.0.21:6443",
    "tokenFile": "/mnt/qnap-node/credentials/k3s/token",
    "nodeName": "s-qnap-node",
    "nodeIP": "100.68.0.23",
}:
    fail(f"unexpected services.k3s config: {d['servicesK3s']}")
if d["tokenFile"] != "/mnt/qnap-node/credentials/k3s/token":
    fail(f"k3s token must come from the share, got {d['tokenFile']!r}")
if d["persistRoot"] != "/var/lib/lxd-node" or d["stateRoot"] != "/var/lib/lxd-node":
    fail("k3s state must stay in the container-local state dir, not /persist")
if "/persist" in d["k3sRequires"]:
    fail("k3s unit still requires /persist inside the container")

if d["sopsSecrets"] or d["sopsTemplates"]:
    fail(f"qnap container must not declare SOPS secrets/templates: {d['sopsSecrets']} {d['sopsTemplates']}")

pre = d["preflightScript"]
if "/mnt/qnap-node/credentials/k3s/token" not in pre or "/run/secrets" in pre:
    fail("k3s preflight does not enforce the share token path only")
if "/mnt/qnap-node" not in d["preflightRequires"]:
    fail("k3s preflight does not wait for the qnap-node share mount")

rancher_mounts = [m for m in d["mounts"] if m["where"] == "/var/lib/rancher"]
if rancher_mounts != [{"what": "/var/lib/lxd-node/var/lib/rancher", "where": "/var/lib/rancher"}]:
    fail(f"unexpected /var/lib/rancher mount: {rancher_mounts}")

neb = d["nebula"]
if not neb["enable"] or neb["isLighthouse"] or neb["sopsFile"] is not None:
    fail(f"testing Nebula overlay must be runtime non-lighthouse: {neb}")
if neb["listenPort"] != 4250:
    fail(f"unexpected nebula listen port {neb['listenPort']}")
rf = neb["runtimeFiles"]
if not rf["enable"]:
    fail("Nebula runtimeFiles mode is not enabled")
expected_rf = {
    "caFile": "/mnt/qnap-node/credentials/nebula/testing/ca.crt",
    "certFile": "/mnt/qnap-node/credentials/nebula/testing/host.crt",
    "keyFile": "/mnt/qnap-node/credentials/nebula/testing/host.key",
    "endpointFile": "/mnt/qnap-node/credentials/nebula/testing/lighthouse-endpoint",
}
for key, want in expected_rf.items():
    if rf[key] != want:
        fail(f"Nebula runtime {key} = {rf[key]!r}, expected {want!r}")

nu = d["nebulaServiceUnit"]
if not nu["execStartPre"] or not any(str(x).startswith("+") and "nebula-testing-runtime-config" in str(x) for x in nu["execStartPre"]):
    fail(f"root Nebula runtime config generation missing: {nu}")
if "/run/nebula-testing/config.json" not in nu["execStart"]:
    fail(f"Nebula runtime config path missing: {nu}")
if not d["k3sPackageVersion"].startswith("1.34"):
    fail(f"qnap node needs cgroup-v1 capable k3s 1.34, got {d['k3sPackageVersion']}")
if d["kubeletCgroupDriver"] != "cgroupfs":
    fail(f"qnap kubelet must use cgroupfs with the private v1 hierarchy, got {d['kubeletCgroupDriver']!r}")
if "/mnt/qnap-node" not in nu["requires"]:
    fail("Nebula service does not wait for the qnap-node share mount")
if "k3s.service" not in nu["before"] and "k3s-agent.service" not in nu["before"]:
    fail("Nebula service is not ordered before k3s")

for svc in ("k3s", "k3s-secret-preflight", "k3s-identity-fence", "lxd-node-updater", "nebula-testing"):
    if svc not in d["services"]:
        fail(f"missing required service {svc}")
for forbidden in ("etcd", "k3s-etcd-snapshot"):
    if forbidden in d["services"]:
        fail(f"agent container must not run {forbidden}")
if "k3s-etcd-snapshot" in d["timers"]:
    fail("agent container must not run etcd snapshot timer")

if 4250 not in d["firewallUdp"] or 6443 not in d["firewallTcp"]:
    fail("testing Nebula/k3s firewall ports missing")
if "nebula.testing" not in d["trusted"]:
    fail("nebula.testing is not a trusted interface")

for key in d["rootKeys"]:
    if "qnap" in key.lower() or "QTS" in key:
        fail("unexpected QNAP/QTS credential in root authorized keys")

# Isolation: no host mounts other than the dedicated qnap-node share device.
forbidden_targets = ("/home", "/root/", "/share/", "/Public", "/Container", "/mnt/homes")
for m in d["mounts"]:
    where = m["where"]
    if any(where.startswith(p) for p in forbidden_targets):
        fail(f"forbidden host mount visible in container config: {m}")

# Source-level guardrails: no QTS/QNAP host credential plumbing or host mounts.
lxd_node = (root / "profiles/nixos/containers/lxd-node.nix").read_text()
node = (root / "nixos/virtual-machine/nixos-anywhere/s-qnap-node/default.nix").read_text()
for name, text in (("lxd-node.nix", lxd_node), ("s-qnap-node/default.nix", node)):
    for bad in ("/share/CE_CACHEDEV", "/mnt/homes", "homes/", "Public/", "Container/", "authorized_keys ="):
        if bad in text:
            fail(f"{name} contains forbidden host-credential/mount literal {bad!r}")
if "fileSystems" in lxd_node or "bindMounts" in lxd_node:
    fail("lxd-node declares an unexpected host filesystem/mount")

# Update flow and credential provisioning scripts remain executable and share-only.
for script in ("scripts/qnap-node-update-bundle.sh", "scripts/qnap-node-credentials.sh", "scripts/qnap-node-join-verify.sh", "scripts/test-qnap-node-join-verify.sh"):
    p = root / script
    if not p.is_file() or not os.access(p, os.X_OK):
        fail(f"{script} missing or not executable")
bundle = (root / "scripts/qnap-node-update-bundle.sh").read_text()
for needle in ("system-path", "store-export", "nix-store", "--export", "tar -C"):
    if needle not in bundle:
        fail(f"update-bundle script lost required flow marker {needle!r}")
creds = (root / "scripts/qnap-node-credentials.sh").read_text()
for needle in ("credentials", "/mnt/qnap-node", "k3s-testing", "nebula-testing"):
    if needle not in creds:
        fail(f"credential provisioning script missing {needle!r}")

# The testing k3s servers need the nested token/encryption keys and the
# deadbeef password key so sops-nix manifests validate without decrypting.
testing_k3s = (root / "secrets/k3s-testing-cluster.yaml").read_text()
if not re.search(r'^k3s:\n(?:[ \t]+.*\n)*?[ \t]+token:', testing_k3s, re.M):
    fail("secrets/k3s-testing-cluster.yaml must nest token/encryption_config under k3s:")
for guest in ("secrets/s-k3s-sigma-testing.yaml", "secrets/s-k3s-tau-testing.yaml"):
    text = (root / guest).read_text()
    if not re.search(r'^deadbeef-passwd:', text, re.M):
        fail(f"{guest} missing deadbeef-passwd for the testing guest host-config")

print("check-qnap-node-k3s-join: PASS (testing k3s agent + Nebula runtime credentials on share, isolated container state, arm64 cross platforms, image/update flow preserved)")
PY

if [ "${QNAP_SKIP_CROSS:-0}" != 1 ]; then
  scripts/verify-cross-build.sh .#s-qnap-node-cross-x86_64 >/dev/null
fi
