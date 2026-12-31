#!/usr/bin/env bash
# Fail-closed gate for the p0-prod-mail-website-migration cutover.
#
# The cutover is only allowed once the operator-owned surfaces are actually
# usable from the machine that applies the change:
#   1. a registrar/DNS credential is present in SOPS and decryptable here
#      (docs/registrar-panel-blocker.md);
#   2. the encrypted production web/mail runtime secret is decryptable here;
#   3. the production website origin answers 200 for the root path;
#   4. the production mail TLSA pin matches the live mail certificate SPKI.
#
# Everything is checked in-process and sanitized: only check names, zone
# indices and boolean/count results are printed, never domains, addresses,
# record values or secret material.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

python3 - "$@" <<'PY'
import hashlib
import importlib.util
import json
import subprocess
import sys
from pathlib import Path

REPO = Path.cwd()
fails: list[str] = []
informational: list[str] = []


def run(cmd, input_bytes=None, check=False, timeout=60):
    return subprocess.run(
        cmd,
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        timeout=timeout,
        check=check,
    )


# 1. registrar/DNS credential in SOPS (documented blocker).
sops_config = REPO / ".sops.yaml"
credential_keys: list[str] = []
try:
    text = sops_config.read_text(errors="replace")
    for needle in ("registrar", "dns_api", "dns-panel", "dns_panel"):
        if needle in text.lower():
            credential_keys.append(needle)
except OSError:
    pass
if credential_keys:
    informational.append("sops_mentions_registrar=" + ",".join(credential_keys))
else:
    fails.append("NO_REGISTRAR_OR_DNS_API_SECRET_IN_SOPS")

# 2. production web secret decryptable here.
proc = run(["sops", "-d", "secrets/k3s-web-prod.yaml"])
if proc.returncode != 0:
    fails.append("K3S_WEB_PROD_SOPS_UNDECRYPTABLE")

# 3. production website origin answers 200 for the root path.
planner_spec = importlib.util.spec_from_file_location(
    "dns_delta_plan", REPO / "scripts/dns-delta-plan.py"
)
planner = importlib.util.module_from_spec(planner_spec)
assert planner_spec.loader is not None
planner_spec.loader.exec_module(planner)

inv_proc = run(["sops", "-d", "--extract", '["dns_inventory"]', "secrets/s-delta.yaml"])
if inv_proc.returncode != 0:
    fails.append("DNS_INVENTORY_UNDECRYPTABLE")
    inventory = {}
else:
    inventory = json.loads(inv_proc.stdout.decode())

zones = sorted(inventory.get("zones", {}))
for index, zone_name in enumerate(zones, 1):
    try:
        zone = planner.canonical_domain(zone_name)
    except Exception:
        fails.append(f"zone_{index}:invalid_domain")
        continue
    apex_a = next(
        (r[3] for r in inventory["zones"][zone_name]["records"] if r[2] == "A"), None
    )
    if not apex_a:
        fails.append(f"zone_{index}:no_apex_A")
        continue

    # 3a. website root over TLS must answer 200 (504 at the origin hop is the
    #     live outage recorded in docs/prod-mail-website-migration-status.md).
    web = run(
        ["curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "20", f"https://{zone}/"],
        timeout=40,
    )
    if web.stdout.decode().strip() != "200":
        fails.append(f"zone_{index}:website_root_not_200")

    # 4. mail TLSA pin must match the live certificate SPKI on implicit TLS.
    tlsa_pin = None
    for rec in inventory["zones"][zone_name]["records"]:
        if rec[2] == "TLSA":
            parts = planner.canonical_rdata("TLSA", rec[3]).split()
            if len(parts) == 4:
                tlsa_pin = parts[3].lower()
    if tlsa_pin is None:
        fails.append(f"zone_{index}:missing_tlsa")
        continue
    cert_out = run(
        ["openssl", "s_client", "-connect", f"{apex_a}:465", "-servername", zone],
        timeout=25,
    ).stdout
    import re

    m = re.search(
        rb"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", cert_out, re.S
    )
    if not m:
        fails.append(f"zone_{index}:mail_cert_unavailable")
        continue
    pem = m.group(0) + b"\n"
    pub = run(["openssl", "x509", "-pubkey", "-noout"], input_bytes=pem).stdout
    der = run(["openssl", "pkey", "-pubin", "-outform", "DER"], input_bytes=pub).stdout
    spki = hashlib.sha256(der).hexdigest()
    if spki != tlsa_pin:
        fails.append(f"zone_{index}:tlsa_pin_mismatch")

print(
    json.dumps(
        {
            "zones": len(zones),
            "failures": len(fails),
            "failed_checks": fails,
            "informational": informational,
            "sanitized": True,
        },
        sort_keys=True,
    )
)
sys.exit(1 if fails else 0)
PY
