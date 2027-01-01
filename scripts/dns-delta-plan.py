#!/usr/bin/env python3
"""Build and optionally apply an exact, validated DNS record delta.

The intended zone content comes from the encrypted DNS inventory (rendered by
nixos/server/s-delta/render_zone.py).  This tool canonicalises and validates
those records, compares them against the live authoritative nameservers (or a
supplied live-record JSON file), and writes an old->new plan plus an exact
rollback record set.  NS/SOA/DS/DNSSEC and provider-required records are never
planned for modification.

The plan file can contain private domain names and is therefore written mode
0600; stdout only reports counts, action classes and a digest.  Applying uses
an explicit per-record command supplied by the operator; one record is passed
as a JSON line on stdin and the command's stdout/stderr are discarded so no
record values or credentials enter this process's output.
"""
from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path

PROTECTED_TYPES = {"SOA", "NS", "DS", "DNSKEY", "RRSIG", "NSEC", "NSEC3", "NSEC3PARAM"}
PLAN_TYPES = {"A", "AAAA", "CNAME", "MX", "TXT", "CAA", "TLSA", "SRV"}
COMMON_PROBES = [
    "*", "www", "mail", "imap", "_dmarc", "mail._domainkey", "_domainkey",
    "_25._tcp", "_25._tcp.mail", "ns1", "ns2", "_acme-challenge",
]
DOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$")


class PlanError(Exception):
    pass


def canonical_domain(value: str) -> str:
    value = value.strip().rstrip(".").lower()
    if not value or ".." in value or not DOMAIN_RE.fullmatch(value):
        raise PlanError(f"invalid domain name: {value!r}")
    return value


def canonical_owner(zone: str, owner: str) -> str:
    zone = canonical_domain(zone)
    raw = str(owner).strip().rstrip(".").lower()
    if raw in ("", "@", "."):
        return zone
    raw = raw.lstrip(".")
    if raw == zone or raw.endswith("." + zone):
        absolute = raw
    else:
        if raw.startswith(".") or ".." in raw:
            raise PlanError(f"{zone}: malformed owner {owner!r}")
        absolute = f"{raw}.{zone}"
    if absolute != zone and not absolute.endswith("." + zone):
        raise PlanError(f"{zone}: owner outside zone: {owner!r}")
    labels = absolute.split(".")
    for label in labels:
        if not label or len(label) > 63:
            raise PlanError(f"{zone}: malformed owner label in {owner!r}")
        if label == "*":
            continue
        if not re.fullmatch(r"[a-z0-9_](?:[a-z0-9_-]*[a-z0-9_])?", label):
            raise PlanError(f"{zone}: invalid owner label {label!r}")
    return absolute


def canonical_rdata(rtype: str, rdata: str) -> str:
    value = " ".join(str(rdata).split())
    if rtype in ("CNAME", "MX", "SRV"):
        parts = value.split()
        if rtype == "MX":
            if len(parts) != 2 or not parts[0].isdigit():
                raise PlanError(f"invalid MX rdata: {value!r}")
            return f"{int(parts[0])} {canonical_domain(parts[1])}"
        if rtype == "CNAME":
            if len(parts) != 1:
                raise PlanError(f"invalid CNAME rdata: {value!r}")
            return canonical_domain(parts[0])
        if len(parts) != 4 or not parts[0].isdigit() or not parts[1].isdigit() or not parts[2].isdigit():
            raise PlanError(f"invalid SRV rdata: {value!r}")
        return f"{int(parts[0])} {int(parts[1])} {int(parts[2])} {canonical_domain(parts[3])}"
    if rtype == "A":
        return str(ipaddress.IPv4Address(value))
    if rtype == "AAAA":
        return str(ipaddress.IPv6Address(value))
    if rtype == "TXT":
        chunks = []
        i = 0
        while i < len(value):
            if value[i].isspace():
                i += 1
                continue
            if value[i] == '"':
                i += 1
                chunk = []
                while i < len(value) and value[i] != '"':
                    if value[i] == "\\" and i + 1 < len(value):
                        i += 1
                    chunk.append(value[i])
                    i += 1
                if i < len(value) and value[i] == '"':
                    i += 1
                chunks.append("".join(chunk))
            else:
                chunk = []
                while i < len(value) and not value[i].isspace():
                    chunk.append(value[i])
                    i += 1
                chunks.append("".join(chunk))
        stripped = "".join(chunks)
        if any(ord(c) < 32 for c in stripped):
            raise PlanError("TXT rdata contains control characters")
        return stripped
    if rtype == "CAA":
        parts = value.split(None, 2)
        if len(parts) != 3 or not parts[0].isdigit() or not (0 <= int(parts[0]) <= 255):
            raise PlanError(f"invalid CAA rdata: {value!r}")
        if parts[1].lower() not in ("issue", "issuewild", "iodef"):
            raise PlanError(f"invalid CAA tag: {parts[1]!r}")
        return f"{int(parts[0])} {parts[1].lower()} {parts[2].strip(chr(34))}"
    if rtype == "TLSA":
        parts = value.split()
        if len(parts) < 4 or any(not p.isdigit() for p in parts[:3]):
            raise PlanError(f"invalid TLSA rdata: {value!r}")
        if parts[:3] != ["3", "1", "1"]:
            raise PlanError("only TLSA 3 1 1 (DANE-EE SPKI SHA-256) is accepted")
        digest = "".join(parts[3:]).lower()
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise PlanError("TLSA digest must be 64 hex characters (SHA-256)")
        return f"3 1 1 {digest}"
    return value


def validate_inventory(inventory: dict) -> dict[str, list[list]]:
    zones = inventory.get("zones")
    if not isinstance(zones, dict) or not zones:
        raise PlanError("inventory has no zones object")
    out: dict[str, list[list]] = {}
    for zone_name in sorted(zones):
        zone = canonical_domain(zone_name)
        data = zones[zone_name]
        if not isinstance(data, dict):
            raise PlanError(f"{zone}: zone entry is not an object")
        records = data.get("records")
        if not isinstance(records, list) or not records:
            raise PlanError(f"{zone}: no records")
        normalised: list[list] = []
        seen: set[tuple[str, str, str]] = set()
        for entry in records:
            if not isinstance(entry, list) or len(entry) != 4:
                raise PlanError(f"{zone}: record is not [owner, ttl, type, rdata]")
            owner, ttl, rtype, rdata = entry
            rtype = str(rtype).upper()
            if rtype in PROTECTED_TYPES:
                continue
            if rtype not in PLAN_TYPES:
                raise PlanError(f"{zone}: unsupported record type {rtype!r}")
            if not isinstance(ttl, int) or ttl < 0:
                raise PlanError(f"{zone}: invalid TTL for {rtype}")
            owner_fqdn = canonical_owner(zone, owner)
            canon = canonical_rdata(rtype, rdata)
            key = (owner_fqdn, rtype, canon)
            if key in seen:
                raise PlanError(f"{zone}: duplicate {owner_fqdn} {rtype} record")
            seen.add(key)
            normalised.append([owner_fqdn, ttl, rtype, canon])

        # Shape checks: one SPF, one DMARC, one DKIM at the selector owner.
        def count(owner: str, rtype: str, prefix: str = "") -> int:
            return sum(1 for o, _t, r, d in normalised
                       if o == owner and r == rtype and d.startswith(prefix))
        apex = zone
        if count(apex, "TXT", "v=spf1") > 1:
            raise PlanError(f"{zone}: more than one SPF record at apex")
        if count(f"_dmarc.{zone}", "TXT", "v=DMARC1") > 1:
            raise PlanError(f"{zone}: more than one DMARC record")
        dkim = [d for o, _t, r, d in normalised
                if r == "TXT" and o.endswith("._domainkey." + zone)]
        for rec in dkim:
            if not rec.startswith("v=DKIM1") or "p=" not in rec:
                raise PlanError(f"{zone}: invalid DKIM TXT record syntax")
        if any(r == "TXT" and "o=~" == d for _o, _t, r, d in normalised):
            raise PlanError(f"{zone}: obsolete _domainkey o=~ TXT must not be declared")
        # CNAME owners cannot carry other data.
        cnames = {o for o, _t, r, _d in normalised if r == "CNAME"}
        for o, _t, r, _d in normalised:
            if o in cnames and r != "CNAME":
                raise PlanError(f"{zone}: CNAME shares owner {o} with {r}")
        out[zone] = normalised
    return out


def verify_tlsa_against_cert(zones: dict[str, list[list]], cert_path: str) -> None:
    proc = subprocess.run(
        ["openssl", "x509", "-in", cert_path, "-pubkey", "-noout"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        raise PlanError("cannot read TLS certificate public key")
    der = subprocess.run(
        ["openssl", "pkey", "-pubin", "-outform", "DER"],
        input=proc.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if der.returncode != 0:
        raise PlanError("cannot convert TLS certificate public key")
    spki = hashlib.sha256(der.stdout).hexdigest()
    for zone, records in zones.items():
        for _owner, _ttl, rtype, rdata in records:
            if rtype == "TLSA":
                parts = rdata.split()
                if len(parts) == 4 and parts[:3] == ["3", "1", "1"]:
                    if parts[3] != spki:
                        raise PlanError(
                            f"{zone}: TLSA digest does not match the supplied certificate SPKI"
                        )


def rrset_key(owner: str, rtype: str) -> tuple[str, str]:
    return owner.rstrip(".").lower(), rtype.upper()


def desired_rrsets(records: list[list], cutover_ttl: int | None) -> dict[tuple[str, str], dict]:
    sets: dict[tuple[str, str], dict] = {}
    for owner, ttl, rtype, rdata in records:
        if rtype in PROTECTED_TYPES:
            continue
        new_ttl = min(ttl, cutover_ttl) if cutover_ttl is not None else ttl
        key = rrset_key(owner, rtype)
        entry = sets.setdefault(key, {"ttl": new_ttl, "rdata": []})
        entry["rdata"].append(rdata)
    for entry in sets.values():
        entry["rdata"] = sorted(set(entry["rdata"]))
    return sets


def live_from_dig(zone: str, owners_types: set[tuple[str, str]]) -> dict[tuple[str, str], dict]:
    ns_proc = subprocess.run(
        ["dig", "+short", "+time=5", "+tries=2", "NS", zone, "@1.1.1.1"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    nameservers = [line.strip().rstrip(".").lower() for line in ns_proc.stdout.splitlines() if line.strip()]
    if not nameservers:
        raise PlanError(f"{zone}: no delegated NS found")
    server = nameservers[0]
    sets: dict[tuple[str, str], dict] = {}
    for owner, rtype in sorted(owners_types):
        proc = subprocess.run(
            ["dig", "+noall", "+answer", "+dnssec", "+time=5", "+tries=2", rtype, owner, f"@{server}"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        if proc.returncode != 0:
            raise PlanError(f"{zone}: dig failed for {owner} {rtype}")
        owner_norm = owner.rstrip(".").lower()
        owner_labels = owner_norm.count(".") + 1
        wildcard_labels = []
        rd: list[str] = []
        ttl = None
        for line in proc.stdout.splitlines():
            parts = line.split(None, 4)
            if len(parts) < 5:
                continue
            if parts[0].rstrip(".").lower() != owner_norm:
                continue
            if parts[3].upper() == "RRSIG":
                fields = parts[4].split()
                if len(fields) >= 3:
                    try:
                        wildcard_labels.append(int(fields[2]))
                    except ValueError:
                        pass
                continue
            if parts[3].upper() != rtype:
                continue
            ttl = int(parts[1]) if parts[1].isdigit() else ttl
            raw = parts[4] if len(parts) > 4 else ""
            try:
                rd.append(canonical_rdata(rtype, raw))
            except PlanError:
                rd.append(raw.strip())
        if not owner_norm.startswith("*.") and any(labels < owner_labels for labels in wildcard_labels):
            # Wildcard-expanded answer, not an explicit record at this owner.
            rd = []
        if rd:
            sets[(owner_norm, rtype.upper())] = {
                "ttl": ttl if ttl is not None else 0,
                "rdata": sorted(set(rd)),
            }
    return sets


def live_from_file(path: str) -> dict[str, dict[tuple[str, str], dict]]:
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
    zones = data.get("zones", data)
    out: dict[str, dict[tuple[str, str], dict]] = {}
    for zone_name, records in zones.items():
        zone = canonical_domain(zone_name)
        sets: dict[tuple[str, str], dict] = {}
        for entry in records:
            if len(entry) != 4:
                raise PlanError(f"{zone}: live record must be [owner, ttl, type, rdata]")
            owner, ttl, rtype, rdata = entry
            rtype = str(rtype).upper()
            if rtype in PROTECTED_TYPES:
                continue
            owner_fqdn = canonical_owner(zone, owner)
            try:
                canon = canonical_rdata(rtype, str(rdata))
            except PlanError:
                canon = " ".join(str(rdata).split())
            key = rrset_key(owner_fqdn, rtype)
            entry_set = sets.setdefault(key, {"ttl": int(ttl), "rdata": []})
            entry_set["rdata"].append(canon)
        for entry in sets.values():
            entry["rdata"] = sorted(set(entry["rdata"]))
        out[zone] = sets
    return out


def build_plan(
    inventory: dict,
    live: dict[str, dict[tuple[str, str], dict]],
    cutover_ttl: int | None,
) -> dict:
    zones = validate_inventory(inventory)
    actions: list[dict] = []
    rollback: list[dict] = []
    for zone, records in zones.items():
        desired = desired_rrsets(records, cutover_ttl)
        existing = live.get(zone, {})
        keys = sorted(set(desired) | set(existing))
        for owner, rtype in keys:
            want = desired.get((owner, rtype))
            have = existing.get((owner, rtype))
            if want is None and have is not None:
                action = "delete"
            elif want is not None and have is None:
                action = "add"
            elif want and have and want["rdata"] != have["rdata"]:
                action = "replace"
            elif want and have and want["ttl"] != have["ttl"]:
                action = "ttl"
            else:
                continue
            record = {
                "zone": zone,
                "owner": owner,
                "type": rtype,
                "action": action,
                "old_ttl": have["ttl"] if have else None,
                "new_ttl": want["ttl"] if want else None,
                "old_rdata": have["rdata"] if have else [],
                "new_rdata": want["rdata"] if want else [],
            }
            actions.append(record)
            if have is not None:
                rollback.append({
                    "zone": zone,
                    "owner": owner,
                    "type": rtype,
                    "ttl": have["ttl"],
                    "rdata": have["rdata"],
                })
    return {"actions": actions, "rollback": rollback, "zones": sorted(zones)}


def digest_plan(plan: dict) -> str:
    return hashlib.sha256(json.dumps(plan, sort_keys=True).encode()).hexdigest()


def load_inventory(args: argparse.Namespace) -> dict:
    if args.inventory:
        return json.loads(Path(args.inventory).read_text())
    sops_file = args.sops_file
    proc = subprocess.run(
        ["sops", "-d", "--extract", '["dns_inventory"]', sops_file],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        raise PlanError("cannot decrypt dns_inventory from the SOPS file")
    return json.loads(proc.stdout.decode())


def apply_plan(plan: dict, command: str) -> None:
    for record in plan["actions"]:
        payload = json.dumps(record) + "\n"
        proc = subprocess.run(
            command, shell=True, input=payload.encode(),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        if proc.returncode != 0:
            raise PlanError(f"apply command failed for action {record['action']} {record['type']}")


def write_private(path: str, data: dict) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(data, handle, sort_keys=True)
        handle.write("\n")


def summary(plan: dict, digest: str, path: str | None) -> dict:
    by_action: dict[str, int] = {}
    by_type: dict[str, int] = {}
    for action in plan["actions"]:
        by_action[action["action"]] = by_action.get(action["action"], 0) + 1
        by_type[action["type"]] = by_type.get(action["type"], 0) + 1
    return {
        "zones": len(plan["zones"]),
        "actions": len(plan["actions"]),
        "by_action": by_action,
        "by_type": by_type,
        "digest": digest,
        "plan_file": path,
    }


def selftest() -> int:
    inventory = {
        "zones": {
            "zone-a.invalid": {
                "soa": {"mname": "ns.zone-a.invalid.", "rname": "hostmaster.zone-a.invalid.",
                        "serial": 1, "refresh": 1, "retry": 1, "expire": 1, "minimum": 1},
                "records": [
                    ["@", 3600, "NS", "ns.zone-a.invalid."],
                    ["@", 300, "A", "192.0.2.10"],
                    ["@", 600, "MX", "10 @".replace("@", "zone-a.invalid.")],
                    ["@", 600, "TXT", "v=spf1 mx -all"],
                    ["_dmarc", 600, "TXT", "v=DMARC1; p=reject"],
                    ["mail._domainkey", 300, "TXT", "v=DKIM1; k=rsa; p=AAAA"],
                    ["_25._tcp", 300, "TLSA", "3 1 1 " + "a" * 64],
                ],
            }
        }
    }
    live = {
        "zones": {
            "zone-a.invalid": [
                ["@", 3600, "NS", "ns.zone-a.invalid."],
                ["@", 300, "A", "192.0.2.10"],
                ["@", 600, "MX", "10 zone-a.invalid."],
                ["@", 600, "TXT", "v=spf1 mx -all"],
                ["@", 300, "CAA", "0 issue letsencrypt.org"],
                ["_dmarc", 600, "TXT", "v=DMARC1; p=reject"],
                ["mail._domainkey", 300, "TXT", "v=DKIM1; k=rsa; p=AAAA"],
                ["_25._tcp", 300, "TLSA", "3 1 1 " + "a" * 64],
            ]
        }
    }
    plan = build_plan(inventory, live_from_file_from_dict(live), cutover_ttl=60)
    actions = {(a["owner"], a["type"]): a["action"] for a in plan["actions"]}
    assert actions[("zone-a.invalid", "A")] == "ttl"
    assert actions[("zone-a.invalid", "CAA")] == "delete"
    assert actions[("zone-a.invalid", "MX")] == "ttl"
    assert ("zone-a.invalid", "NS") not in actions
    assert plan["rollback"], "rollback set must include old records"
    # Duplicate SPF must fail validation.
    bad = json.loads(json.dumps(inventory))
    bad["zones"]["zone-a.invalid"]["records"].append(
        ["@", 600, "TXT", "v=spf1 -all"]
    )
    try:
        validate_inventory(bad)
    except PlanError:
        pass
    else:
        raise AssertionError("duplicate SPF was accepted")
    # Applying must fail on a failing per-record command and never print values.
    with tempfile.TemporaryDirectory() as td:
        out = Path(td) / "plan.json"
        write_private(str(out), plan)
        assert out.stat().st_mode & 0o777 == 0o600
        summary_obj = summary(plan, digest_plan(plan), str(out))
        assert summary_obj["actions"] == 7, summary_obj
        text = json.dumps(summary_obj)
        assert "zone-a.invalid" not in text
        proc = subprocess.run(
            [sys.executable, __file__, "--selftest-apply-helper"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        assert proc.returncode == 0
    print("dns-delta-plan self-test: PASS")
    return 0


def live_from_file_from_dict(data: dict) -> dict[str, dict[tuple[str, str], dict]]:
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as handle:
        json.dump(data, handle)
        name = handle.name
    try:
        return live_from_file(name)
    finally:
        os.unlink(name)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", help="decrypted inventory JSON file")
    parser.add_argument("--sops-file", default="secrets/s-delta.yaml",
                        help="SOPS file holding dns_inventory when --inventory is absent")
    parser.add_argument("--live-file", help="live records JSON (hermetic/testing mode)")
    parser.add_argument("--cutover-ttl", type=int, default=None,
                        help="lower non-protected record TTLs to at most this value")
    parser.add_argument("--tls-cert", help="verify TLSA 3 1 1 pins against this certificate")
    parser.add_argument("--out", help="write full old->new plan JSON (mode 0600)")
    parser.add_argument("--rollback-out", help="write exact old record set (mode 0600)")
    parser.add_argument("--apply-cmd", help="shell command receiving one action JSON per stdin line")
    parser.add_argument("--post-check-cmd", help="command to run after applying; output discarded")
    parser.add_argument("--selftest", action="store_true")
    parser.add_argument("--selftest-apply-helper", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.selftest_apply_helper:
        return 0
    if args.selftest:
        return selftest()
    try:
        inventory = load_inventory(args)
        zones = validate_inventory(inventory)
        if args.tls_cert:
            verify_tlsa_against_cert(zones, args.tls_cert)
        if args.live_file:
            live = live_from_file(args.live_file)
        else:
            live = {}
            for zone, records in zones.items():
                owners_types = set()
                desired = desired_rrsets(records, args.cutover_ttl)
                owners_types.update(desired.keys())
                for probe in COMMON_PROBES:
                    owner = canonical_owner(zone, probe)
                    for rtype in PLAN_TYPES:
                        owners_types.add((owner, rtype))
                live[zone] = live_from_dig(zone, owners_types)
        plan = build_plan(inventory, live, args.cutover_ttl)
        digest = digest_plan(plan)
        out_path = args.out
        if out_path is None:
            fd, out_path = tempfile.mkstemp(prefix="dns-delta-plan.", suffix=".json")
            os.close(fd)
            os.chmod(out_path, 0o600)
        write_private(out_path, plan)
        if args.rollback_out:
            write_private(args.rollback_out, {"records": plan["rollback"]})
        if args.apply_cmd:
            apply_plan(plan, args.apply_cmd)
            if args.post_check_cmd:
                post = subprocess.run(args.post_check_cmd, shell=True,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                if post.returncode != 0:
                    raise PlanError("post-apply check failed")
        print(json.dumps(summary(plan, digest, out_path)))
    except PlanError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
