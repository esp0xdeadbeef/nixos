#!/usr/bin/env python3
"""Targeted check for the tax-share NixOS module and its SOPS-rendered routes.

Runs on the local machine with no deploy: a real targeted NixOS eval of the
prod k3s portal hosts (`s-k3s-sigma-prod`, `s-k3s-tau-prod`) plus execution of
the module's runtime render script against synthetic SOPS-derived domain /
authority material to prove:

  * the share module is enabled on the portal host
  * the runtime nginx vhost for the business service host (`tax-portal.<business>`)
    carries the `/share/` route and the business OIDC client/issuer/redirect
    URI (issuer `https://auth.<authority>/application/o/tax-portal-business/`)
    distinct from the private client
  * a missing business domain fails closed
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
HOSTS = ["s-k3s-sigma-prod", "s-k3s-tau-prod"]
RUNTIME_DIR = "/run/{host}/tax-share"
DOMAIN_FILE = "/run/secrets/context-domains.json"
AUTHORITY_FILE = "/run/secrets/context-authority.json"
SHARE_SOPS_FILE = "/run/secrets/tax-portal-share"


def run(cmd, **kw):
    proc = subprocess.run(cmd, cwd=REPO, capture_output=True, text=True, **kw)
    if proc.returncode != 0:
        raise SystemExit(f"check-tax-share-module: FAIL: {' '.join(cmd)}\n{proc.stderr[-2000:]}")
    return proc.stdout


def fail(message: str) -> None:
    raise SystemExit(f"check-tax-share-module: FAIL: {message}")


def eval_host(host: str) -> dict:
    return json.loads(run([
        "nix", "eval", "--no-write-lock-file", "--json",
        f".#nixosConfigurations.{host}.config", "--apply", """
c: {
  share = c.profiles.web.taxShare.enable;
  nginx = c.services.nginx.enable;
  append = c.services.nginx.appendHttpConfig or "";
  render = c.systemd.services."${c.networking.hostName}-tax-share-render".script or "";
  service = c.systemd.services."${c.networking.hostName}-tax-share".serviceConfig.ExecStart or "";
  env = c.systemd.services."${c.networking.hostName}-tax-share".environment or {};
  secrets = builtins.attrNames c.sops.secrets;
}
""",
    ]))


def main() -> int:
    yq_path = run(["nix", "eval", "--raw", "nixpkgs#yq-go.outPath"]).strip()
    yq_bin = str(Path(yq_path) / "bin")

    # Hermetic service/selftest coverage.
    run([sys.executable, "profiles/nixos/web/tax-share.py", "--selftest"])
    run([sys.executable, "scripts/test-tax-share.py"])
    run([sys.executable, "scripts/rekey", "--selftest"])

    for host in HOSTS:
        data = eval_host(host)
        if not data["share"]:
            fail(f"{host}: profiles.web.taxShare not enabled")
        if not data["nginx"]:
            fail(f"{host}: nginx not enabled for the /share/ vhost")
        expected_include = f"/run/{host}/tax-share/tax-share-nginx.conf"
        if f"include {expected_include};" not in data["append"]:
            fail(f"{host}: nginx appendHttpConfig lacks the runtime /share/ include")
        if "tax-share.py serve" not in data["service"]:
            fail(f"{host}: share service unit not wired to tax-share.py serve")
        if "tax_portal_share" not in " ".join(data["secrets"]) and "tax-portal-share" not in data["secrets"]:
            fail(f"{host}: SOPS share secret not declared")
        script = data["render"]
        for needle in ("tax-portal.$business", "location ^~ /share/", "tax-portal-business", "auth.$authority"):
            if needle not in script:
                fail(f"{host}: render script missing {needle!r}")

        # Execute the real render script with synthetic SOPS material.
        runtime = f"/run/{host}/tax-share"
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            rt = root / "runtime"
            rt.mkdir()
            sops_yaml = root / "tax-portal-share.yaml"
            sops_yaml.write_text(
                "tax-portal-share/psk: test-active-psk\n"
                "tax-portal-share/previous_psk: ''\n"
                "tax-portal-share/code: test-code\n"
                "tax-portal-share/oidc_business_client_id: tax-portal-business\n"
                "tax-portal-share/oidc_business_client_secret: test-secret\n"
                "tax-portal-share/oidc_business_groups: tax-portal-owner,tax-portal-accountant\n"
                "tax-portal-share/oidc_accountant_client_id: tax-portal-accountant\n"
                "tax-portal-share/oidc_accountant_client_secret: test-secret-2\n"
                "tax-portal-share/oidc_accountant_groups: tax-portal-accountant\n"
            )
            domains = root / "domains.json"
            domains.write_text(json.dumps({"business": "business.example.test", "private": "private.example.test"}))
            authority = root / "authority.json"
            authority.write_text(json.dumps({"authority": "base.example.test"}))
            substituted = (
                script.replace(runtime, str(rt))
                .replace(SHARE_SOPS_FILE, str(sops_yaml))
                .replace(DOMAIN_FILE, str(domains))
                .replace(AUTHORITY_FILE, str(authority))
            )
            env = dict(os.environ)
            env["PATH"] = f"{yq_bin}:{env.get('PATH', '')}"
            proc = subprocess.run(["bash", "-c", substituted], cwd=REPO, capture_output=True, text=True, env=env)
            if proc.returncode != 0:
                fail(f"{host}: render script failed: {proc.stderr[-1000:]}")
            nginx_conf = (rt / "tax-share-nginx.conf").read_text()
            oidc = json.loads((rt / "tax-share-oidc.json").read_text())
            if "server_name tax-portal.business.example.test;" not in nginx_conf:
                fail(f"{host}: rendered nginx vhost lacks the SOPS business host")
            if "location ^~ /share/" not in nginx_conf:
                fail(f"{host}: rendered nginx vhost lacks the /share/ route")
            if "proxy_pass http://127.0.0.1:8092;" not in nginx_conf:
                fail(f"{host}: rendered /share/ route does not proxy to the share service")
            if oidc.get("issuer") != "https://auth.base.example.test/application/o/tax-portal-business/":
                fail(f"{host}: rendered OIDC issuer is not the central Authentik authority")
            if oidc.get("redirect_uri") != "https://tax-portal.business.example.test/share/oidc/callback":
                fail(f"{host}: rendered OIDC redirect URI is not the SOPS business host")
            if oidc.get("client_id") != "tax-portal-business":
                fail(f"{host}: rendered OIDC client is not the business client")
            if oidc.get("client_id") == "private":
                fail(f"{host}: private client leaked into the business context")
            if "tax-portal-owner" not in oidc.get("groups", []) or "tax-portal-accountant" not in oidc.get("groups", []):
                fail(f"{host}: rendered OIDC groups missing business/accountant role")
            # flattened SOPS secret must be mode 0400 in tmpfs (runtime dir)
            secret = rt / "tax-portal-share.json"
            if not secret.is_file() or (secret.stat().st_mode & 0o777) != 0o400:
                fail(f"{host}: flattened SOPS secret is not a 0400 runtime file")
            if "test-active-psk" in nginx_conf or "test-active-psk" in json.dumps(oidc):
                fail(f"{host}: share PSK leaked into rendered nginx/oidc config")
            # Real nginx syntax check of the rendered /share/ vhost include.
            nginx_bin = str(Path(run(["nix", "eval", "--raw", "nixpkgs#nginx.outPath"]).strip()) / "bin")
            cert = root / "fullchain.pem"
            key = root / "key.pem"
            subprocess.run(
                ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(key),
                 "-out", str(cert), "-days", "1", "-subj", "/CN=tax-portal.business.example.test"],
                check=True, capture_output=True,
            )
            nginx_rendered = nginx_conf.replace(str(rt / "fullchain.pem"), str(cert)).replace(
                "/var/lib/acme/ingress/fullchain.pem", str(cert)
            ).replace("/var/lib/acme/ingress/key.pem", str(key))
            inc = rt / "tax-share-nginx.inc"
            inc.write_text(nginx_rendered)
            main_conf = root / "nginx.conf"
            main_conf.write_text(
                "pid " + str(root / "nginx.pid") + ";\n"
                "error_log " + str(root / "error.log") + ";\n"
                "events {}\n"
                "http {\n"
                "  access_log off;\n"
                f"  include {inc};\n"
                "}\n"
            )
            nginx_test = subprocess.run(
                [f"{nginx_bin}/nginx", "-t", "-p", str(root), "-c", str(main_conf)],
                capture_output=True, text=True,
            )
            if nginx_test.returncode != 0:
                fail(f"{host}: nginx -t rejects the rendered /share/ vhost: {nginx_test.stderr[-800:]}")
            print(f"PASS {host}: nginx -t accepts the rendered business-host /share/ vhost")

            # fail closed when the business domain is missing
            domains.write_text(json.dumps({"private": "private.example.test"}))
            # clean rendered files so a partial render cannot satisfy the check
            for stale in ("tax-share-nginx.conf", "tax-share-oidc.json"):
                (rt / stale).unlink(missing_ok=True)
            proc = subprocess.run(["bash", "-c", substituted], cwd=REPO, capture_output=True, text=True, env=env)
            if proc.returncode == 0:
                fail(f"{host}: missing business domain did not fail closed")
            if (rt / "tax-share-nginx.conf").exists() or (rt / "tax-share-oidc.json").exists():
                fail(f"{host}: missing business domain still rendered routes")
        print(f"PASS {host}: share module enabled, /share/ nginx route + business OIDC rendered from SOPS domain/authority, fail-closed")

    print("check-tax-share-module: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
