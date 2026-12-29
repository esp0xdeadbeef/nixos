#!/usr/bin/env python3
"""Sanitized post-cutover/pre-cutover monitor for mail and website migration.

All zone names, addresses and record values stay in memory; output only uses
stable zone indices and check names so monitoring logs contain no private
values.  Run with --jsonl to keep an append-only operator audit record.
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
import importlib.util
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
PLANNER = HERE / "dns-delta-plan.py"


def load_planner():
    spec = importlib.util.spec_from_file_location("dns_delta_plan", PLANNER)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


def load_inventory(args) -> dict:
    if args.inventory:
        return json.loads(Path(args.inventory).read_text())
    proc = subprocess.run(
        ["sops", "-d", "--extract", '["dns_inventory"]', args.sops_file],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        raise SystemExit("cannot decrypt dns_inventory")
    return json.loads(proc.stdout.decode())


def dig(args: list[str], timeout: int = 10) -> str:
    proc = subprocess.run(
        ["dig", *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, timeout=timeout,
    )
    if proc.returncode != 0:
        raise OSError("dig failed")
    return proc.stdout


def check_dns(zone: str, records: list[list], planner, server: str) -> dict:
    result = {"dnssec_ad": False, "record_mismatches": 0, "mx_present": False}
    try:
        soa = dig(["+dnssec", "+nocd", "+short", "SOA", zone, "@1.1.1.1"])
        raw = dig(["+dnssec", "+nocd", "SOA", zone, "@1.1.1.1"])
        result["dnssec_ad"] = bool(re.search(r"flags:.*\bad\b", raw)) or " ad;" in raw
        result["soa_present"] = bool(soa.strip())
    except Exception:
        result["soa_present"] = False
    for rec in records:
        owner, _ttl, rtype, rdata = rec
        if rtype in planner.PROTECTED_TYPES:
            continue
        if rtype == "MX":
            result["mx_present"] = True
        try:
            fqdn = zone if owner in ("@", "") else f"{owner}.{zone}"
            raw = dig(["+noall", "+answer", "+time=3", "+tries=1", rtype, fqdn, "@" + server])
            got = []
            for line in raw.splitlines():
                parts = line.split(None, 4)
                if len(parts) >= 5 and parts[3].upper() == rtype and parts[0].rstrip(".").lower() == fqdn:
                    if parts[3].upper() == "RRSIG":
                        continue
                    try:
                        got.append(planner.canonical_rdata(rtype, parts[4]))
                    except Exception:
                        got.append(parts[4])
            want = planner.canonical_rdata(rtype, rdata)
            if want not in got:
                result["record_mismatches"] += 1
        except Exception:
            result["record_mismatches"] += 1
    return result


def curl(url: str, extra: list[str] | None = None, timeout: int = 15) -> tuple[int, str, dict]:
    cmd = [
        "curl", "-sS", "-o", "/dev/null", "--max-time", str(timeout),
        "-D", "-", "-w", "\n__CODE__%{http_code} __REDIR__%{redirect_url}\n",
    ]
    if extra:
        cmd.extend(extra)
    cmd.append(url)
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    text = proc.stdout
    code = 0
    redirect = ""
    match = re.search(r"__CODE__(\d{3}) __REDIR__(.*)", text)
    if match:
        code = int(match.group(1))
        redirect = match.group(2).strip()
    headers = {}
    for line in text.splitlines():
        if ":" in line and not line.startswith("HTTP/"):
            k, _, v = line.partition(":")
            headers[k.strip().lower()] = v.strip()
    return code, redirect, headers


def cert_spki_days(host: str, port: int) -> tuple[str | None, int | None, bool]:
    # STARTTLS for 25/587; implicit TLS for 465/993/443.
    connect = f"{host}:{port}"
    if port in (25, 587):
        proc = subprocess.run(
            ["openssl", "s_client", "-starttls", "smtp", "-servername", host,
             "-connect", connect, "-quit"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=20,
        )
    else:
        proc = subprocess.run(
            ["openssl", "s_client", "-servername", host, "-connect", connect, "-quit"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=20,
        )
    if proc.returncode != 0 or not proc.stdout:
        return None, None, False
    x509 = subprocess.run(
        ["openssl", "x509", "-noout", "-enddate"],
        input=proc.stdout, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    if x509.returncode != 0:
        return None, None, False
    not_after = x509.stdout.decode().strip().partition("=")[2]
    days = None
    try:
        expiry = datetime.datetime.strptime(not_after, "%b %d %H:%M:%S %Y %Z")
        days = (expiry - datetime.datetime.utcnow()).days
    except ValueError:
        pass
    # Convert PEM cert from s_client output to DER public key and hash it.
    cert_proc = subprocess.run(
        ["openssl", "x509", "-pubkey", "-noout"],
        input=proc.stdout, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    if cert_proc.returncode != 0:
        return None, days, False
    der = subprocess.run(
        ["openssl", "pkey", "-pubin", "-outform", "DER"],
        input=cert_proc.stdout, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    if der.returncode != 0:
        return None, days, False
    return hashlib.sha256(der.stdout).hexdigest(), days, True


def tcp_open(host: str, port: int, timeout: float = 5.0) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def check_web(domain: str, edge_host: str | None = None) -> dict:
    results: dict[str, object] = {}
    resolve = []
    if edge_host:
        resolve = ["--resolve", f"{domain}:443:{edge_host}", "--resolve", f"{domain}:80:{edge_host}"]
    try:
        code, _, headers = curl(f"https://{domain}/", resolve)
        results["https_ok"] = code == 200
        results["hsts"] = "strict-transport-security" in headers
        results["xcto"] = "x-content-type-options" in headers
        results["xfo"] = "x-frame-options" in headers
        results["csp"] = "content-security-policy" in headers
    except Exception:
        results.update({"https_ok": False, "hsts": False, "xcto": False, "xfo": False, "csp": False})
    for name, path in (("terms", "/voorwaarden/"), ("security_txt", "/.well-known/security.txt")):
        try:
            code, _, _ = curl(f"https://{domain}{path}", resolve)
            results[f"{name}_ok"] = code == 200
        except Exception:
            results[f"{name}_ok"] = False
    try:
        code, redirect, _ = curl(f"http://{domain}/", resolve)
        results["http_redirects_https"] = code in (301, 302, 307, 308) and redirect.startswith("https://")
    except Exception:
        results["http_redirects_https"] = False
    try:
        spki, days, tls_ok = cert_spki_days(domain, 443)
        results["tls_ok"] = tls_ok
        results["cert_days_ok"] = days is not None and days >= 14
    except Exception:
        results.update({"tls_ok": False, "cert_days_ok": False})
    return results


def check_mail(domain: str, records: list[list], planner) -> dict:
    tlsa = None
    for owner, _ttl, rtype, rdata in records:
        if rtype == "TLSA":
            try:
                tlsa = planner.canonical_rdata("TLSA", rdata).split()[3]
            except Exception:
                tlsa = None
    results = {"ports": {}, "tlsa_match": False}
    for port in (25, 465, 587, 143, 993):
        results["ports"][str(port)] = tcp_open(domain, port)
    for port in (25, 465, 993):
        if not results["ports"].get(str(port)):
            continue
        try:
            spki, days, ok = cert_spki_days(domain, port)
            if ok:
                results["tlsa_match"] = bool(tlsa and spki == tlsa and (days is None or days >= 14))
        except Exception:
            pass
    return results


def sanitized_report(inventory: dict, args, planner) -> dict:
    zones = sorted(inventory.get("zones", {}))
    report: dict[str, object] = {
        "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "zones": len(zones),
        "checks": [],
        "failures": 0,
    }
    for index, zone_name in enumerate(zones, 1):
        zone = planner.canonical_domain(zone_name)
        records = inventory["zones"][zone_name]["records"]
        entry: dict[str, object] = {"zone": f"zone_{index}"}
        if args.check_dns:
            try:
                ns = subprocess.run(
                    ["dig", "+short", "NS", zone, "@1.1.1.1"],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=10,
                ).stdout.split()
                server = ns[0].rstrip(".") if ns else "ns1.dns.nl"
                entry["dns"] = check_dns(zone, records, planner, server)
            except Exception:
                entry["dns"] = {"error": True}
            if isinstance(entry["dns"], dict):
                dns = entry["dns"]
                if not dns.get("dnssec_ad") or dns.get("record_mismatches", 1) != 0:
                    report["failures"] = int(report["failures"]) + 1
        if args.check_web:
            entry["web"] = check_web(zone, args.edge_host)
            web = entry["web"]
            if isinstance(web, dict):
                for key in ("https_ok", "hsts", "xcto", "xfo", "csp", "terms_ok",
                            "security_txt_ok", "http_redirects_https", "tls_ok", "cert_days_ok"):
                    if not web.get(key):
                        report["failures"] = int(report["failures"]) + 1
                        break
        if args.check_mail:
            has_mx = any(r[2] == "MX" for r in records)
            if has_mx:
                entry["mail"] = check_mail(zone, records, planner)
                mail = entry["mail"]
                if isinstance(mail, dict):
                    ports = mail.get("ports", {})
                    if not (mail.get("tlsa_match") and isinstance(ports, dict)
                            and all(ports.get(str(p)) for p in (25, 465, 587, 143, 993))):
                        report["failures"] = int(report["failures"]) + 1
        report["checks"].append(entry)  # type: ignore[union-attr]
    return report


def selftest() -> int:
    planner = load_planner()
    inv = {"zones": {"example.invalid": {"records": [
        ["@", 300, "A", "192.0.2.1"],
        ["@", 300, "MX", "10 example.invalid."],
        ["_25._tcp", 300, "TLSA", "3 1 1 " + "0" * 64],
    ]}}}
    ns = argparse.Namespace(inventory=None, sops_file="", check_dns=False,
                            check_web=False, check_mail=False, edge_host=None)
    report = sanitized_report(inv, ns, planner)
    text = json.dumps(report)
    assert "example.invalid" not in text
    assert "192.0.2.1" not in text
    assert "zone_1" in text
    ns.check_mail = True
    report = sanitized_report(inv, ns, planner)
    assert "example.invalid" not in json.dumps(report)
    print("prod-mail-website-monitor self-test: PASS")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", help="decrypted inventory JSON")
    parser.add_argument("--sops-file", default=str(REPO / "secrets/s-delta.yaml"))
    parser.add_argument("--edge-host", help="optional edge address to pin checks against")
    parser.add_argument("--check-dns", action="store_true", default=False)
    parser.add_argument("--check-web", action="store_true", default=False)
    parser.add_argument("--check-mail", action="store_true", default=False)
    parser.add_argument("--all", action="store_true", help="enable dns, web and mail checks")
    parser.add_argument("--jsonl", help="append sanitized JSON report to this file")
    parser.add_argument("--interval", type=int, default=0, help="repeat every N seconds")
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args()
    if args.selftest:
        return selftest()
    if args.all:
        args.check_dns = args.check_web = args.check_mail = True
    if not (args.check_dns or args.check_web or args.check_mail):
        args.check_dns = args.check_web = args.check_mail = True
    planner = load_planner()
    while True:
        inventory = load_inventory(args)
        report = sanitized_report(inventory, args, planner)
        line = json.dumps(report, sort_keys=True)
        print(line)
        if args.jsonl:
            with open(args.jsonl, "a", encoding="utf-8") as handle:
                handle.write(line + "\n")
                handle.flush()
        if not args.interval:
            return 1 if report["failures"] else 0
        time.sleep(args.interval)


if __name__ == "__main__":
    raise SystemExit(main())
