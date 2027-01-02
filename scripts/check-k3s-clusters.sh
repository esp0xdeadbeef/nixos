#!/usr/bin/env bash
# Eval-level checks for the three isolated trust-zone k3s/etcd clusters
# (prod, preprod, testing), the parameterized Nebula overlays and edge routes.
# Never prints secret values or decrypts SOPS documents.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

python3 - <<'PY'
import json
import os
import subprocess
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
for literal in ["100.66.", "100.67.", "100.68.", "autopersist-etcd", "etcd-cluster.yaml", "s-delta", "s-k3s-tau", "s-k3s-sigma"]:
    if literal in etcd_profile:
        fail(f"etcd.nix still hardcodes {literal!r}")

# Parameterized Nebula profile must not hardcode an environment's addresses,
# CA names or tun device.
nebula_profile = Path("profiles/nixos/network/nebula-cluster.nix").read_text()
for literal in ["100.66.", "100.67.", "100.68.", "nebula-cluster-ca-crt", "nebula-prod-ca-crt", "nebula.preprod", "nebula.prod", "nebula.testing"]:
    if literal in nebula_profile:
        fail(f"nebula-cluster.nix still hardcodes {literal!r}")

selector = """c: {
  role = c.local.k3s.role;
  datastore = c.local.k3s.datastore;
  etcdCluster = c.local.k3s.etcdCluster;
  flannelInterface = c.local.k3s.flannelInterface;
  k3sAfter = c.systemd.services.k3s.after;
  k3sWants = c.systemd.services.k3s.wants;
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
  overlays = c.local.network.nebula-clusters;
  sopsSecrets = builtins.mapAttrs (_: v: v.sopsFile) c.sops.secrets;
  systemdServices = builtins.attrNames c.systemd.services;
  sopsTemplates = builtins.attrNames c.sops.templates;
  firewallPorts = c.networking.firewall.allowedTCPPorts;
  firewallUdpPorts = c.networking.firewall.allowedUDPPorts;
  extraCommands = c.networking.firewall.extraCommands;
  nasSources = if c ? local && c.local ? backup && c.local.backup ? nasMirror
    then map (s: { inherit (s) name path; }) c.local.backup.nasMirror.sources else [];
}"""

edge_selector = """c: {
  overlays = c.local.network.nebula-clusters;
  sopsSecrets = builtins.mapAttrs (_: v: v.sopsFile) c.sops.secrets;
  systemdServices = builtins.attrNames c.systemd.services;
  sopsTemplates = builtins.attrNames c.sops.templates;
  nebulaTemplates = builtins.mapAttrs (_: v: v.content) c.sops.templates;
  meshLighthousePort = c.local.network.nebula-mesh-lighthouse.listenPort;
  meshMemberPort = c.local.network.nebula-mesh.listenPort;
  firewallUdpPorts = c.networking.firewall.allowedUDPPorts;
  extraCommands = c.networking.firewall.extraCommands;
  ingressEnable = c.local.ingress.enable;
  ingressRuntimeSops = toString c.local.ingress.runtimeSopsFile;
  ingressUpstreams = c.local.ingress.upstreams;
}"""

clusters = {
    "prod": {
        "servers": ["s-k3s-sigma-prod", "s-k3s-tau-prod"],
        "members": {
            "s-delta-prod": ("100.67.0.20", 12379, 12380),
            "s-k3s-sigma-prod": ("100.67.0.23", 2379, 2380),
            "s-k3s-tau-prod": ("100.67.0.24", 2379, 2380),
        },
        "etcdFile": "secrets/etcd-prod-cluster.yaml",
        "token": "autopersist-etcd-prod",
        "prefix": "prod_",
        "nebulaService": "nebula-prod.service",
        "tun": "nebula.prod",
        "subnet": "100.67.",
        "secretPrefix": "nebula-prod",
        "hostFiles": {
            "s-k3s-sigma-prod": "secrets/s-k3s-sigma-prod.yaml",
            "s-k3s-tau-prod": "secrets/s-k3s-tau-prod.yaml",
        },
    },
    "preprod": {
        "servers": ["s-k3s-sigma", "s-k3s-tau"],
        "members": {
            "s-delta": ("100.66.0.20", 2379, 2380),
            "s-k3s-tau": ("100.66.0.21", 2379, 2380),
            "s-k3s-sigma": ("100.66.0.22", 2379, 2380),
        },
        "etcdFile": "secrets/etcd-preprod-cluster.yaml",
        "token": "autopersist-etcd-preprod",
        "prefix": "preprod_",
        "nebulaService": "nebula-preprod.service",
        "tun": "nebula.preprod",
        "subnet": "100.66.",
        "secretPrefix": "nebula-preprod",
        "hostFiles": {
            "s-k3s-sigma": "secrets/s-k3s-sigma.yaml",
            "s-k3s-tau": "secrets/s-k3s-tau.yaml",
        },
    },
    "testing": {
        "servers": ["s-k3s-sigma-testing", "s-k3s-tau-testing"],
        "members": {
            "s-delta-testing": ("100.68.0.20", 13379, 13380),
            "s-k3s-sigma-testing": ("100.68.0.21", 2379, 2380),
            "s-k3s-tau-testing": ("100.68.0.22", 2379, 2380),
        },
        "etcdFile": "secrets/etcd-testing-cluster.yaml",
        "token": "autopersist-etcd-testing",
        "prefix": "testing_",
        "nebulaService": "nebula-testing.service",
        "tun": "nebula.testing",
        "subnet": "100.68.",
        "secretPrefix": "nebula-testing",
        "hostFiles": {
            "s-k3s-sigma-testing": "secrets/s-k3s-sigma-testing.yaml",
            "s-k3s-tau-testing": "secrets/s-k3s-tau-testing.yaml",
        },
    },
}

def check_members(members, expected, label):
    got = {m["name"]: (m["ip"], m["clientPort"], m["peerPort"]) for m in members}
    if got != expected:
        fail(f"{label}: unexpected etcd members {got}")
    if len(members) != 3:
        fail(f"{label}: expected 3 members, got {len(members)}")

all_members = {}
for env, spec in clusters.items():
    all_members[env] = spec["members"]
    for host in spec["servers"]:
        c = nix_eval(f".#nixosConfigurations.{host}.config", selector)
        if c["role"] != "server" or c["datastore"] != "external-etcd":
            fail(f"{host}: role/datastore = {c['role']}/{c['datastore']}")
        if c["etcdCluster"] != env:
            fail(f"{host}: etcdCluster = {c['etcdCluster']}, expected {env}")
        if not c["etcdServiceEnable"]:
            fail(f"{host}: services.etcd is not enabled")
        if c["etcdToken"] != spec["token"]:
            fail(f"{host}: etcd token is not the {env} token")
        if c["etcdName"] != host:
            fail(f"{host}: etcd name = {c['etcdName']}")
        check_members(c["localEtcd"][env]["members"], spec["members"], f"{host} {env}")
        if not c["localEtcd"][env]["enable"]:
            fail(f"{host}: local.etcd.{env} is not enabled")
        if not c["localEtcd"][env]["sopsFile"].endswith("/" + spec["etcdFile"]):
            fail(f"{host}: {env} etcd sops file is not {spec['etcdFile']}")
        if c["localEtcd"][env]["nebulaService"] != spec["nebulaService"]:
            fail(f"{host}: etcd nebulaService = {c['localEtcd'][env]['nebulaService']}")
        if not any(k.startswith(spec["prefix"] + "etcd_") for k in c["sopsSecrets"]):
            fail(f"{host}: {env} etcd SOPS secret declarations missing")
        if c["etcdCA"] != f"/run/secrets/{spec['prefix']}etcd_ca_crt":
            fail(f"{host}: {env} datastore CA = {c['etcdCA']}")
        if c["etcdCerts"] != "/run/secrets/%setcd_%s_crt" % (spec["prefix"], host.replace("-", "_")):
            fail(f"{host}: {env} datastore cert = {c['etcdCerts']}")
        if not c["snapshotEnable"] or c["snapshotTimer"] == "":
            fail(f"{host}: etcd snapshot timer not enabled")
        for marker in [f"{m['ip']}:{m['clientPort']}" for m in c["localEtcd"][env]["members"]] + [
            f"/run/secrets/{spec['prefix']}etcd_ca_crt",
            "/run/secrets/%setcd_%s_crt" % (spec["prefix"], host.replace("-", "_")),
        ]:
            if marker not in c["snapshotScript"]:
                fail(f"{host}: snapshot script missing {marker}")
        for other, ospec in clusters.items():
            if other == env:
                continue
            if ospec["subnet"] in c["snapshotScript"]:
                fail(f"{host}: {env} snapshot script references {other} overlay")
        # k3s Flannel/API/etcd must use only this cluster's overlay.
        if c["flannelInterface"] != spec["tun"]:
            fail(f"{host}: flannelInterface = {c['flannelInterface']}, expected {spec['tun']}")
        if spec["nebulaService"] not in c["k3sAfter"] or spec["nebulaService"] not in c["k3sWants"]:
            fail(f"{host}: k3s does not depend on {spec['nebulaService']}")
        if set(c["overlays"]) != {env}:
            fail(f"{host}: enabled overlays = {sorted(c['overlays'])}, expected only {env}")
        ov = c["overlays"][env]
        if not ov["enable"] or ov.get("isLighthouse", False):
            fail(f"{host}: {env} overlay flags are wrong")
        if not ov["sopsFile"].endswith("/" + spec["hostFiles"][host]):
            fail(f"{host}: {env} overlay sopsFile = {ov['sopsFile']}")
        for suffix in ["ca-crt", "host-crt", "host-key", "lighthouse-endpoint"]:
            name = f"{spec['secretPrefix']}-{suffix}"
            if name not in c["sopsSecrets"]:
                fail(f"{host}: missing overlay SOPS secret {name}")
            if not c["sopsSecrets"][name].endswith("/" + spec["hostFiles"][host]) or c["sopsSecrets"][name] != ov["sopsFile"]:
                fail(f"{host}: overlay secret {name} uses wrong SOPS file")
        for other, ospec in clusters.items():
            if other == env:
                continue
            for suffix in ["ca-crt", "host-crt", "host-key", "lighthouse-endpoint"]:
                if f"{ospec['secretPrefix']}-{suffix}" in c["sopsSecrets"]:
                    fail(f"{host}: {env} host declares {other} overlay secret")
        if spec["nebulaService"].removesuffix(".service") not in c["systemdServices"]:
            fail(f"{host}: missing {spec['nebulaService']}")
        if f"nebula-{env}.json" not in c["sopsTemplates"]:
            fail(f"{host}: missing nebula-{env}.json template")
        if not any(t.startswith("nebula-") and t.endswith(".json") for t in c["sopsTemplates"]):
            fail(f"{host}: no Nebula template declared")

# s-delta runs the third etcd member of all three clusters with distinct
# addresses/ports/data dirs/tokens/SOPS files, and is lighthouse in all three.
delta = nix_eval(".#nixosConfigurations.s-delta.config", selector)
for env, spec in clusters.items():
    inst = delta["localEtcd"].get(env)
    if not inst or not inst["enable"]:
        fail(f"s-delta: {env} etcd member missing/disabled")
    if not inst["sopsFile"].endswith("/" + spec["etcdFile"]):
        fail(f"s-delta: {env} etcd sops file mismatch")
for a in clusters:
    for b in clusters:
        if a >= b:
            continue
        ia, ib = delta["localEtcd"][a], delta["localEtcd"][b]
        for field in ["ip", "clientPort", "peerPort", "dataDir", "initialClusterToken", "sopsFile"]:
            if ia[field] == ib[field]:
                fail(f"s-delta: {a}/{b} etcd members share {field}")
for unit in ["etcd", "etcd-prod", "etcd-testing"]:
    if unit not in delta["systemdServices"]:
        fail(f"s-delta: missing {unit}")
for port in [2379, 2380, 12379, 12380, 13379, 13380]:
    if port not in delta["firewallPorts"]:
        fail(f"s-delta: firewall missing etcd port {port}")
if set(delta["overlays"]) != set(clusters):
    fail(f"s-delta: enabled overlays = {sorted(delta['overlays'])}")
delta_overlay_files = set()
delta_ports = set()
for env, spec in clusters.items():
    ov = delta["overlays"][env]
    if not ov["enable"] or not ov.get("isLighthouse", False):
        fail(f"s-delta: {env} overlay must be enabled lighthouse")
    if ov["listenPort"] in delta_ports:
        fail(f"s-delta: duplicate overlay listen port {ov['listenPort']}")
    delta_ports.add(ov["listenPort"])
    delta_overlay_files.add(ov["sopsFile"])
if len(delta_overlay_files) != 3:
    fail("s-delta: overlays do not have distinct SOPS files")
if "nebula.prod" not in delta["extraCommands"] or "nebula.preprod" not in delta["extraCommands"] or "nebula.testing" not in delta["extraCommands"]:
    fail("s-delta: cross-overlay forwarding isolation missing")

# s-gamma is the interchangeable edge role: it is a member of all three
# overlays, has its own per-environment overlay SOPS files and the same
# edge-ingress runtime contract, without depending on k3s agent membership.
gamma = nix_eval(".#nixosConfigurations.s-gamma.config", edge_selector)
if set(gamma["overlays"]) != set(clusters):
    fail(f"s-gamma: enabled overlays = {sorted(gamma['overlays'])}")
gamma_ports = set()
gamma_files = set()
for env, spec in clusters.items():
    ov = gamma["overlays"][env]
    if not ov["enable"] or ov.get("isLighthouse", False):
        fail(f"s-gamma: {env} overlay flags are wrong")
    if ov["listenPort"] in gamma_ports:
        fail(f"s-gamma: duplicate overlay listen port {ov['listenPort']}")
    gamma_ports.add(ov["listenPort"])
    gamma_files.add(ov["sopsFile"])
    if not ov["sopsFile"].endswith(f"/secrets/s-gamma-{env}-nebula.yaml"):
        fail(f"s-gamma: wrong {env} overlay sopsFile")
if len(gamma_files) != 3:
    fail("s-gamma: overlays do not have distinct SOPS files")
if not gamma["ingressRuntimeSops"].endswith("/secrets/s-gamma-edge.yaml"):
    fail("s-gamma: edge runtime SOPS file is not s-gamma-edge.yaml")
if "nebula.prod" not in gamma["extraCommands"] or "nebula.preprod" not in gamma["extraCommands"] or "nebula.testing" not in gamma["extraCommands"]:
    fail("s-gamma: cross-overlay forwarding isolation missing")
if "nebula-ingress" in gamma["systemdServices"]:
    fail("s-gamma: unexpected nginx service")
if "k3s.service" in gamma["systemdServices"]:
    fail("s-gamma: edge capability must not require k3s")

# Both edge hosts carry the same overlay membership and the same portable
# ingress contract; s-delta currently enables it, s-gamma imports it for the
# active-passive switch.
delta_edge = nix_eval(".#nixosConfigurations.s-delta.config", edge_selector)
if not delta_edge["ingressEnable"]:
    fail("s-delta: ingress is not enabled")
if not delta_edge["ingressRuntimeSops"].endswith("/secrets/s-delta-runtime.yaml"):
    fail("s-delta: wrong ingress runtime SOPS file")
if set(delta_edge["overlays"]) != set(gamma["overlays"]):
    fail("edge hosts do not share the same three overlay memberships")

# s-delta listener/port ownership: the three trust-zone overlay listeners must
# not collide with each other or with the nebula.mesh lighthouse/member roles
# (the mesh lighthouse was moved to 4255 precisely because the preprod overlay
# owns 4242 on this host). Every listener must be open on the firewall and the
# rendered Nebula configs must be lighthouses with their own tun device.
delta_edge_ports = set()
for env, spec in clusters.items():
    ov = delta_edge["overlays"][env]
    delta_edge_ports.add(ov["listenPort"])
if delta_edge["meshLighthousePort"] in delta_edge_ports:
    fail(f"s-delta: nebula.mesh lighthouse port {delta_edge['meshLighthousePort']} collides with an overlay listener")
if delta_edge["meshMemberPort"] in delta_edge_ports:
    fail(f"s-delta: nebula.mesh member port {delta_edge['meshMemberPort']} collides with an overlay listener")
for port in sorted(delta_edge_ports) + [delta_edge["meshLighthousePort"]]:
    if port not in delta_edge["firewallUdpPorts"]:
        fail(f"s-delta: firewall missing UDP port {port}")
for env, spec in clusters.items():
    tmpl = delta_edge["nebulaTemplates"].get(f"nebula-{env}.json")
    if tmpl is None:
        fail(f"s-delta: missing rendered nebula-{env}.json")
    rendered = json.loads(tmpl)
    if rendered.get("lighthouse", {}).get("am_lighthouse") is not True:
        fail(f"s-delta: nebula-{env}.json is not a lighthouse")
    if rendered.get("listen", {}).get("port") != delta_edge["overlays"][env]["listenPort"]:
        fail(f"s-delta: nebula-{env}.json listen port does not match overlay listenPort")
    if rendered.get("tun", {}).get("dev") != spec["tun"]:
        fail(f"s-delta: nebula-{env}.json tun dev is not {spec['tun']}")
    if rendered.get("static_host_map", {}):
        fail(f"s-delta: lighthouse nebula-{env}.json must not carry a static_host_map")

edge_profile = Path("profiles/nixos/network/edge-ingress.nix").read_text()
if "services.k3s" in edge_profile:
    fail("edge-ingress profile still depends on k3s membership")

# NAS/offsite backup wiring for the three clusters.
for host, expected in {
    "s-sigma": {"s-k3s-sigma/k3s-server", "s-k3s-sigma-prod/k3s-server", "s-k3s-sigma-testing/k3s-server"},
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
    "s-sigma": ["s-k3s-sigma-snapshots", "s-k3s-sigma-prod-snapshots", "s-k3s-sigma-testing-snapshots"],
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

print("check-k3s-clusters: PASS (prod + preprod + testing isolated external-etcd/Nebula overlays, s-delta tri-member, edge capability, snapshots/backup)")
PY

./scripts/test-etcd-restore.sh
./scripts/test-offsite-backup.sh
