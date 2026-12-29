#!/usr/bin/env bash
# FS-990/FS-991 eval + hermetic checks for the context-segmented k3s platform.
# Never prints secret values; never reads protected prod-network surfaces.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

python3 profiles/nixos/containers/render-context-manifests.py --selftest
python3 profiles/nixos/containers/k3s-fence.py --selftest
python3 profiles/nixos/containers/check-k3s-supply.py --selftest
python3 scripts/check-s-gamma-ssh-target-schema.py --selftest
python3 scripts/test-edge-switch.py

python3 - <<'PY'
import json, subprocess, sys
from pathlib import Path

def run_nix(expr, expect_fail=False):
    proc = subprocess.run(
        ["nix", "eval", "--impure", "--json", "--no-write-lock-file", "--expr", expr],
        capture_output=True, text=True,
    )
    if expect_fail:
        if proc.returncode == 0:
            raise SystemExit("check-k3s-contexts: FAIL: negative case unexpectedly evaluated")
        return proc.stderr
    if proc.returncode != 0:
        raise SystemExit(f"check-k3s-contexts: FAIL: {proc.stderr[-2000:]}")
    return json.loads(proc.stdout)

def fail(msg):
    raise SystemExit(f"check-k3s-contexts: FAIL: {msg}")

base = """
let f = builtins.getFlake (toString ./.);
    lib = f.inputs.nixpkgs.legacyPackages.x86_64-linux.lib;
    producer = import ./library/10-vms/nixos-shell-vm/context-realization-producer.nix { inherit lib; };
    renderer = import ./profiles/nixos/containers/k3s-context-renderer.nix { inherit lib; };
in
"""
intents = {
    "neon": ("./prod-network/testing/intent-neon.nix", "./prod-network/testing/inventory-neon.nix", "s-router-neon-new"),
    "cobalt": ("./prod-network/testing/intent-cobalt.nix", "./prod-network/testing/inventory-cobalt.nix", "s-router-cobalt-new"),
}
realizations = {}
for site, (ipath, invpath, host) in intents.items():
    expr = base + f"""
      let intent = (import {ipath}).esp0xdeadbeef.{site};
          inv = import {invpath} {{ hostName = "{host}"; }};
          r = producer.produce {{ site = "{site}"; intent = intent; inventory = inv; environment = "testing"; }};
          out = renderer.render {{ realization = r; environment = "testing"; site = "{site}"; }};
          ingress = builtins.fromJSON out.manifests."contexts/ctx-private/50-ingress.yaml";
          backup = builtins.fromJSON out.manifests."contexts/ctx-private/31-backup-policy.yaml";
          cilium = builtins.fromJSON out.manifests."contexts/ctx-private/41-cilium-networkpolicy.yaml";
          kyverno = builtins.fromJSON out.manifests."cluster/kyverno-context-guardrails.yaml";
          capsule = builtins.fromJSON out.manifests."contexts/ctx-private/43-capsule-tenant.yaml";
          nad = builtins.fromJSON out.manifests."contexts/ctx-private/42-multus-nad.yaml";
          defaultDeny = builtins.fromJSON out.manifests."contexts/ctx-private/40-default-deny.yaml";
          rbac = builtins.fromJSON out.manifests."contexts/ctx-private/11-role.yaml";
          ns = builtins.fromJSON out.manifests."contexts/ctx-private/00-namespace.yaml";
          quota = builtins.fromJSON out.manifests."contexts/ctx-private/20-resourcequota.yaml";
          egress = builtins.fromJSON out.manifests."platform/egress-proxy-deploy.yaml";
          operatorJob = builtins.fromJSON out.manifests."platform/operator-p000-tests-job.yaml";
          manifests = out.manifests;
      in {{
        realization = r;
        summary = out.summary;
        manifestKeys = builtins.attrNames out.manifests;
        ingress = ingress;
        backup = backup;
        cilium = cilium;
        kyverno = kyverno;
        capsule = capsule;
        nad = nad;
        defaultDeny = defaultDeny;
        rbac = rbac;
        ns = ns;
        quota = quota;
        egress = egress;
        operatorJob = operatorJob;
        manifests = manifests;
      }}
    """
    data = run_nix(expr)
    r = data["realization"]
    if r["schemaRevision"] != "gamp-workload-context-realization/v1":
        fail(f"{site}: wrong realization schema")
    if not r["policies"]["defaultDeny"] or not r["policies"]["crossSiteDefaultDeny"]:
        fail(f"{site}: default-deny policy missing")
    names = [c["name"] for c in r["contexts"]]
    if names != ["private", "business", "shared-profiles", "operator", "client"]:
        fail(f"{site}: unexpected contexts {names}")
    # Cross-context/site deny relations are explicit and default deny holds.
    rels = r["siteRelations"]
    for c in ("private", "business", "operator", "client"):
        if not any(x["fromContext"] == c and x["toSite"] != site and x["action"] == "deny" for x in rels):
            fail(f"{site}: missing cross-site deny for {c}")
    namespaces = data["summary"]["namespaces"]
    if len(namespaces) != len(set(namespaces)):
        fail(f"{site}: namespace collision")
    vlans = [c["vlan"] for c in r["contexts"]]
    if len(vlans) != len(set(vlans)):
        fail(f"{site}: vlan collision")
    if data["ns"]["metadata"]["labels"]["pod-security.kubernetes.io/enforce"] != "restricted":
        fail(f"{site}: PSA not restricted")
    if data["defaultDeny"]["spec"]["policyTypes"] != ["Ingress", "Egress"]:
        fail(f"{site}: NetworkPolicy not default-deny both directions")
    if data["cilium"]["kind"] != "CiliumNetworkPolicy":
        fail(f"{site}: CiliumNetworkPolicy missing")
    # Cilium egress explicitly allows only DNS, own namespace and egress proxy; no cross-site allow.
    egress_blocks = data["cilium"]["spec"]["egress"]
    text_egress = json.dumps(egress_blocks)
    if "ctx-egress" not in text_egress or "kube-dns" not in text_egress:
        fail(f"{site}: Cilium explicit egress allows missing")
    if "ctx-private" in text_egress and "ctx-business" in text_egress:
        fail(f"{site}: Cilium allows cross-context traffic")
    if data["kyverno"]["spec"]["validationFailureAction"] != "Enforce":
        fail(f"{site}: Kyverno not enforcing")
    ky = json.dumps(data["kyverno"])
    for needle in ("hostPath", "hostNetwork", "ClusterRoleBinding", "secretName"):
        if needle not in ky:
            fail(f"{site}: Kyverno guardrail missing {needle}")
    if data["capsule"]["kind"] != "Tenant":
        fail(f"{site}: Capsule Tenant missing")
    if isinstance(data["capsule"]["spec"]["networkPolicies"], dict) is False:
        fail(f"{site}: Capsule networkPolicies not enabled object")
    if data["nad"]["kind"] != "NetworkAttachmentDefinition":
        fail(f"{site}: Multus NAD missing")
    if data["nad"]["metadata"]["labels"]["autopersist.io/site"] != site:
        fail(f"{site}: NAD site label wrong")
    cfg = json.loads(data["nad"]["spec"]["config"])
    if cfg["vlan"] != next(c["vlan"] for c in r["contexts"] if c["name"] == "private"):
        fail(f"{site}: NAD vlan does not match normalized realization")
    # Scoped secret/RBAC: no cluster-admin or secrets list.
    rbac_rules = json.dumps(data["rbac"]["rules"])
    if "secrets" not in rbac_rules or "list" in json.dumps(data["rbac"]["rules"][1]["verbs"]):
        fail(f"{site}: RBAC secret scope is too broad")
    # Ingress host remains a SOPS placeholder; domain literal must not be in repo manifests.
    ingress_host = data["ingress"]["spec"]["rules"][0]["host"]
    if not ingress_host.startswith("__SOPS_CONTEXT_DOMAIN_") or not ingress_host.endswith("__"):
        fail(f"{site}: ingress host is not a runtime SOPS placeholder")
    if data["ingress"]["metadata"]["annotations"]["autopersist.io/domain-secret-key"] == "":
        fail(f"{site}: ingress domain secret key missing")
    # Backup policy is encrypted, environment-scoped, no live cross-site CIFS.
    bd = data["backup"]["data"]
    if bd["encrypted"] != "true" or bd["noLiveCrossSiteCifs"] != "true" or bd["environment"] != "testing":
        fail(f"{site}: backup policy not encrypted/env-scoped/no-CIFS")
    # Egress proxy deployment is least privilege, fail-closed policy rendered.
    if data["egress"]["spec"]["template"]["spec"]["automountServiceAccountToken"] is not False:
        fail(f"{site}: egress proxy has API token mounted")
    if data["quota"]["kind"] != "ResourceQuota":
        fail(f"{site}: quota missing")
    # Every context namespace receives a complete isolated manifest set.
    for ns in namespaces:
        for suffix in ("00-namespace.yaml","10-serviceaccount.yaml","11-role.yaml","12-rolebinding.yaml",
                       "20-resourcequota.yaml","21-limitrange.yaml","30-pvc.yaml","31-backup-policy.yaml",
                       "40-default-deny.yaml","41-cilium-networkpolicy.yaml","42-multus-nad.yaml",
                       "43-capsule-tenant.yaml","50-ingress.yaml"):
            key = f"contexts/{ns}/{suffix}"
            if key not in data["manifests"]:
                fail(f"{site}: missing manifest {key}")
    job = data["operatorJob"]
    if job["metadata"]["namespace"] != "ctx-operator" or job["spec"]["template"]["spec"]["automountServiceAccountToken"] is not False:
        fail(f"{site}: operator P000-P099 test job isolation wrong")
    job_text = json.dumps(job)
    if "hostPath" in job_text or "privileged" in job_text or "authorized_keys" in job_text:
        fail(f"{site}: operator test job has host/privileged access")
    realizations[site] = r

# Raw intent/inventory input to the renderer fails closed.
bad = base + """
  renderer.render { realization = (import ./prod-network/testing/intent-neon.nix).esp0xdeadbeef.neon; environment = "testing"; site = "neon"; }
"""
err = run_nix(bad, expect_fail=True)
if "raw intent/inventory input rejected" not in err:
    fail("raw intent input rejection message missing")

# Negative model cases fail closed: overlapping prefix, unknown overlay, cross-context allow.
negatives = [
    ("overlap", "intent = intent0 // { contextSegmentation = intent0.contextSegmentation // { contexts = map (c: if c.name == \"business\" then c // { tenant = \"neon-clients\"; } else c) intent0.contextSegmentation.contexts; }; }; inv = inv0;"),
    ("unknown-overlay", "intent = intent0; inv = inv0 // { contextProfiles = inv0.contextProfiles // { contexts = inv0.contextProfiles.contexts // { private = inv0.contextProfiles.contexts.private // { overlay = \"not-a-real-overlay\"; }; }; }; };"),
    ("widen-allow", "intent = intent0 // { contextSegmentation = intent0.contextSegmentation // { siteRelations = intent0.contextSegmentation.siteRelations ++ [ { id = \"bad-widen\"; fromSite = \"neon\"; fromContext = \"private\"; toSite = \"cobalt\"; toContext = \"business\"; trafficClass = \"any\"; action = \"allow\"; reason = \"bad\"; } ]; }; }; inv = inv0;"),
    ("client-flat-name", "intent = intent0; inv = inv0; clientContexts = [ { id = \"deadbeefcafe\"; clientName = \"flat-invented\"; } ];"),
    ("client-bad-id", "intent = intent0; inv = inv0; clientContexts = [ { id = \"not-hex\"; projectId = 1; } ];"),
]
for label, mutation in negatives:
    client_line = "" if "clientContexts" in mutation else "clientContexts = [ ];"
    expr = base + f"""
      let intent0 = (import ./prod-network/testing/intent-neon.nix).esp0xdeadbeef.neon;
          inv0 = import ./prod-network/testing/inventory-neon.nix {{ hostName = "s-router-neon-new"; }};
          {client_line}
          {mutation}
      in producer.produce {{ site = "neon"; intent = intent; inventory = inv; clientContexts = clientContexts; environment = "testing"; }}
    """
    try:
        err = run_nix(expr, expect_fail=True)
    except SystemExit as exc:
        fail(f"negative {label}: {exc}")
    if "context-realization:" not in err:
        fail(f"negative {label} did not fail closed with context-realization diagnostic: {err[-500:]}")

print("check-k3s-contexts: PASS (normalized realization, Multus/Cilium/Kyverno/Capsule, per-context isolation/backup/ingress, fail-closed negatives)")
PY

# Ensure every k3s server enables the context platform, node identity comes
# from inventory/hostname, join-key/CA preflight+fencing are present, prod is
# offline via the decoupled supply layer, and cobalt is isolated.
for host in s-k3s-sigma s-k3s-tau s-k3s-sigma-prod s-k3s-tau-prod s-k3s-sigma-testing s-k3s-tau-testing s-k3s-cobalt; do
  nix eval --no-write-lock-file --json ".#nixosConfigurations.${host}.config" --apply '
    c: {
      summary = c.local.k3sContexts.renderedSummary;
      nodeName = c.local.k3s.nodeName;
      datastore = c.local.k3s.datastore;
      services = builtins.attrNames c.systemd.services;
      preflight = c.systemd.services.k3s-secret-preflight.script or "";
      k3sRequires = c.systemd.services.k3s.requires or [];
      supplyOffline = c.local.k3sSupply.prodOffline or false;
      supplyManifest = c.services.k3s.manifests."autopersist-supply-contract.yaml".content or null;
      extraCommands = c.networking.firewall.extraCommands;
      sopsSecrets = builtins.attrNames c.sops.secrets;
      environment = c.local.k3sContexts.environment;
    }' 2>/dev/null | python3 -c '
import json,sys
host=sys.argv[1]
d=json.load(sys.stdin)
s=d["summary"]
assert s.get("defaultDeny") and s.get("crossSiteDefaultDeny"), (host, s)
assert s.get("manifestCount",0) >= 70, (host, s)
assert d["nodeName"] == host, (host, d["nodeName"])
assert "k3s-secret-preflight" in d["services"], host
assert "k3s-identity-fence" in d["services"], host
assert "k3s-secret-preflight.service" in d["k3sRequires"], host
assert len(d["preflight"]) > 50, host
assert "! -r" in d["preflight"] and "! -s" in d["preflight"] and "exit 1" in d["preflight"], host
if host.endswith("-prod"):
    assert d["supplyOffline"] is True, host
    assert "AUTOPERSIST_OFFLINE_EGRESS" in d["extraCommands"], host
    assert d["supplyManifest"]["data"]["mode"] == "decoupled", host
    assert d["supplyManifest"]["data"]["publicInternet"] == "false", host
if host == "s-k3s-cobalt":
    assert d["datastore"] == "embedded", host
    assert d["environment"] == "prod", host
    assert "nebula-prod-ca-crt" not in d["sopsSecrets"], host
    assert "etcd_ca_crt" not in d["sopsSecrets"], host
    assert d["supplyOffline"] is True, host
' "$host" || { echo "check-k3s-contexts: FAIL: $host platform/preflight/fence/offline check" >&2; exit 1; }
done
nix eval --no-write-lock-file --json '.#nixosConfigurations.s-sigma.config' --apply '
  c: { enable = c.local.k3sSupplyLayer.enable; services = builtins.attrNames c.systemd.services; timers = builtins.attrNames c.systemd.timers; }' 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["enable"] and "k3s-supply-publish" in d["services"] and "k3s-supply-publish" in d["timers"], d
' || { echo "check-k3s-contexts: FAIL: operator supply layer missing on s-sigma" >&2; exit 1; }
echo "check-k3s-contexts: PASS (all k3s servers render context platform; node preflight/fence; offline prod supply; isolated cobalt)"
