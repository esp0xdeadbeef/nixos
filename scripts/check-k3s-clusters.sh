#!/usr/bin/env bash
# Eval-level checks for the parameterized k3s/etcd clusters, prod external-etcd
# conversion, snapshots and NAS backup wiring. Never prints secret values or
# decrypts SOPS documents.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

python3 - <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

def nix_eval(attr, apply=None):
    cmd = ["nix", "eval", "--no-write-lock-file", "--json", attr]
    if apply:
        cmd += ["--apply", apply]
    out = subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL)
    return json.loads(out)

def fail(msg):
    raise SystemExit(f"check-k3s-clusters: FAIL: {msg}")

# etcd profile must stay generic: no cluster literals.
etcd_profile = Path("profiles/nixos/containers/etcd.nix").read_text()
for literal in ["100.66.", "100.67.", "autopersist-etcd", "etcd-cluster.yaml", "s-delta", "s-k3s-tau", "s-k3s-sigma"]:
    if literal in etcd_profile:
        fail(f"etcd.nix still hardcodes {literal!r}")

selector = """c: {
  role = c.local.k3s.role;
  datastore = c.local.k3s.datastore;
  etcdCluster = c.local.k3s.etcdCluster;
  snapshotEnable = c.local.k3s.etcdSnapshot.enable;
  snapshotScript = c.systemd.services.k3s-etcd-snapshot.script or "";
  snapshotTimer = c.systemd.timers.k3s-etcd-snapshot.timerConfig.OnCalendar or "";
  etcdServiceEnable = c.services.etcd.enable;
  etcdName = c.services.etcd.name;
  etcdClusterMembers = c.services.etcd.initialCluster;
  etcdToken = c.services.etcd.initialClusterToken;
  etcdCerts = c.services.etcd.certFile;
  etcdCA = c.services.etcd.trustedCaFile;
  localEtcd = c.local.etcd;
  sopsSecrets = builtins.mapAttrs (_: v: v.sopsFile) c.sops.secrets;
  systemdServices = builtins.attrNames c.systemd.services;
  firewallPorts = c.networking.firewall.allowedTCPPorts;
  nasSources = if c ? local && c.local ? backup && c.local.backup ? nasMirror
    then map (s: { inherit (s) name path; }) c.local.backup.nasMirror.sources else [];
}"""

prod_members = {
    "s-delta-prod": ("100.67.0.20", 12379, 12380),
    "s-k3s-sigma-prod": ("100.67.0.23", 2379, 2380),
    "s-k3s-tau-prod": ("100.67.0.24", 2379, 2380),
}
shared_members = {
    "s-delta": ("100.66.0.20", 2379, 2380),
    "s-k3s-tau": ("100.66.0.21", 2379, 2380),
    "s-k3s-sigma": ("100.66.0.22", 2379, 2380),
}

def check_members(members, expected, label):
    got = {m["name"]: (m["ip"], m["clientPort"], m["peerPort"]) for m in members}
    if got != expected:
        fail(f"{label}: unexpected etcd members {got}")
    if len(members) != 3:
        fail(f"{label}: expected 3 members, got {len(members)}")

prod = {}
for host in ["s-k3s-sigma-prod", "s-k3s-tau-prod"]:
    c = nix_eval(f".#nixosConfigurations.{host}.config", selector)
    prod[host] = c
    if c["role"] != "server" or c["datastore"] != "external-etcd":
        fail(f"{host}: role/datastore = {c['role']}/{c['datastore']}")
    if c["etcdCluster"] != "prod":
        fail(f"{host}: etcdCluster = {c['etcdCluster']}")
    if not c["etcdServiceEnable"]:
        fail(f"{host}: services.etcd is not enabled")
    if c["etcdToken"] != "autopersist-etcd-prod":
        fail(f"{host}: etcd token is not the prod token")
    if c["etcdName"] != host:
        fail(f"{host}: etcd name = {c['etcdName']}")
    check_members(c["localEtcd"]["prod"]["members"], prod_members, f"{host} prod")
    if not c["localEtcd"]["prod"]["enable"]:
        fail(f"{host}: local.etcd.prod is not enabled")
    if c["localEtcd"]["prod"]["sopsFile"].endswith("/secrets/etcd-prod-cluster.yaml") is False:
        fail(f"{host}: prod etcd sops file is not etcd-prod-cluster.yaml")
    if not any(k.startswith("prod_etcd_") for k in c["sopsSecrets"]):
        fail(f"{host}: prod etcd SOPS secret declarations missing")
    if not c["snapshotEnable"] or c["snapshotTimer"] == "":
        fail(f"{host}: etcd snapshot timer not enabled")
    for marker in ["100.67.0.20:12379", "100.67.0.23:2379", "100.67.0.24:2379",
                   "/run/secrets/prod_etcd_ca_crt",
                   "/run/secrets/prod_etcd_%s_crt" % host.replace("-", "_")]:
        if marker not in c["snapshotScript"]:
            fail(f"{host}: snapshot script missing {marker}")
    if "100.66." in c["snapshotScript"]:
        fail(f"{host}: prod snapshot script references shared cluster")
    if c["etcdCA"] != "/run/secrets/prod_etcd_ca_crt":
        fail(f"{host}: prod datastore CA = {c['etcdCA']}")
    if c["etcdCerts"] != "/run/secrets/prod_etcd_%s_crt" % host.replace("-", "_"):
        fail(f"{host}: prod datastore cert = {c['etcdCerts']}")

# Shared/preprod-testing servers stay external-etcd and parameterized.
for host in ["s-k3s-sigma", "s-k3s-tau"]:
    c = nix_eval(f".#nixosConfigurations.{host}.config", selector)
    if c["role"] != "server" or c["datastore"] != "external-etcd":
        fail(f"{host}: role/datastore = {c['role']}/{c['datastore']}")
    if c["etcdCluster"] != "shared":
        fail(f"{host}: etcdCluster = {c['etcdCluster']}")
    check_members(c["localEtcd"]["shared"]["members"], shared_members, f"{host} shared")
    if not c["snapshotEnable"]:
        fail(f"{host}: shared etcd snapshot timer not enabled")
    if not c["localEtcd"]["shared"]["sopsFile"].endswith("/secrets/etcd-cluster.yaml"):
        fail(f"{host}: shared etcd sops file is not etcd-cluster.yaml")
    if "100.67." in c["snapshotScript"]:
        fail(f"{host}: shared snapshot script references prod cluster")

# s-delta carries both third members with distinct ports/data dirs/secrets/tokens.
delta = nix_eval(".#nixosConfigurations.s-delta.config", selector)
shared = delta["localEtcd"]["shared"]
prod_delta = delta["localEtcd"]["prod"]
if not (shared["enable"] and prod_delta["enable"]):
    fail("s-delta: both shared and prod etcd members must be enabled")
if (shared["ip"], shared["clientPort"], shared["peerPort"]) == (prod_delta["ip"], prod_delta["clientPort"], prod_delta["peerPort"]):
    fail("s-delta: shared and prod etcd members share address/ports")
if shared["dataDir"] == prod_delta["dataDir"]:
    fail("s-delta: shared and prod etcd members share dataDir")
if shared["initialClusterToken"] == prod_delta["initialClusterToken"]:
    fail("s-delta: shared and prod etcd members share token")
if shared["sopsFile"] == prod_delta["sopsFile"]:
    fail("s-delta: shared and prod etcd members share SOPS file")
for unit in ["etcd", "etcd-prod"]:
    if unit not in delta["systemdServices"]:
        fail(f"s-delta: missing {unit}")
for port in [2379, 2380, 12379, 12380]:
    if port not in delta["firewallPorts"]:
        fail(f"s-delta: firewall missing etcd port {port}")

# NAS backup includes both prod server state trees and both shared server trees.
for host, expected in {
    "s-sigma": {"s-k3s-sigma/k3s-server", "s-k3s-sigma-prod/k3s-server"},
    "s-tau": {"s-k3s-tau/k3s-server", "s-k3s-tau-prod/k3s-server"},
}.items():
    sources = nix_eval(
        f".#nixosConfigurations.{host}.config.local.backup.nasMirror.sources",
        "ss: map (s: { inherit (s) name path; }) ss",
    )
    names = {s["name"] for s in sources}
    missing = expected - names
    if missing:
        fail(f"{host}: nasMirror missing sources {sorted(missing)}")

# Offsite target on s-gamma and encrypted snapshot push on both hypervisors.
target = nix_eval(
    ".#nixosConfigurations.s-gamma.config",
    """c: {
      enable = c.local.backup.offsiteTarget.enable;
      bindAddress = c.local.backup.offsiteTarget.bindAddress;
      port = c.local.backup.offsiteTarget.port;
      root = c.local.backup.offsiteTarget.root;
      units = builtins.attrNames c.systemd.services;
      secrets = builtins.attrNames c.sops.secrets;
    }""",
)
if not target["enable"] or target["bindAddress"] != "100.64.0.15" or target["port"] != 48730:
    fail(f"s-gamma offsite target misconfigured: {target}")
if "offsite-rsyncd" not in target["units"] or "offsite_rsync_password" not in target["secrets"]:
    fail("s-gamma offsite rsyncd service or secret missing")

for host, names in {
    "s-sigma": ["s-k3s-sigma-snapshots", "s-k3s-sigma-prod-snapshots"],
    "s-tau": ["s-k3s-tau-snapshots", "s-k3s-tau-prod-snapshots"],
}.items():
    off = nix_eval(
        f".#nixosConfigurations.{host}.config",
        """c: {
          enable = c.local.backup.offsite.enable;
          target = c.local.backup.offsite.target;
          port = c.local.backup.offsite.port;
          sources = map (s: { inherit (s) name path; }) c.local.backup.offsite.sources;
          units = builtins.attrNames c.systemd.services;
          timers = builtins.attrNames c.systemd.timers;
          secrets = builtins.attrNames c.sops.secrets;
        }""",
    )
    if not off["enable"] or off["target"] != "100.64.0.15" or off["port"] != 48730:
        fail(f"{host}: offsite push target misconfigured")
    got = {s["name"] for s in off["sources"]}
    if set(names) - got:
        fail(f"{host}: offsite sources missing {sorted(set(names) - got)}")
    if "offsite-backup" not in off["units"] or "offsite-backup" not in off["timers"]:
        fail(f"{host}: offsite backup service/timer missing")
    if not {"offsite_rsync_password", "offsite_age_recipients"}.issubset(off["secrets"]):
        fail(f"{host}: offsite secrets missing")

# Docs + restore/offsite verification tests are wired.
backup_doc = Path("docs/backup.md").read_text()
for needle in ["s-k3s-sigma-prod/k3s-server", "s-k3s-tau-prod/k3s-server",
               "etcdutl snapshot restore", "Prod restore verification",
               "scripts/test-etcd-restore.sh", "scripts/test-offsite-backup.sh",
               "offsite-backups/k3s", "offsite-rsyncd.service"]:
    if needle not in backup_doc:
        fail(f"docs/backup.md missing {needle!r}")
for test_script in ["scripts/test-etcd-restore.sh", "scripts/test-offsite-backup.sh"]:
    if not os.access(test_script, os.X_OK):
        fail(f"{test_script} is not executable")

# No prod k3s server config asks for embedded SQLite.
for host in prod:
    if "datastore = \"embedded\"" in Path(f"nixos/virtual-machine/nixos-shell-vm/{host}/default.nix").read_text():
        fail(f"{host}: still configures embedded datastore")

print("check-k3s-clusters: PASS (prod + shared/preprod-testing external-etcd, s-delta dual members, snapshots, NAS/offsite backup, restore docs)")
PY

./scripts/test-etcd-restore.sh
./scripts/test-offsite-backup.sh
