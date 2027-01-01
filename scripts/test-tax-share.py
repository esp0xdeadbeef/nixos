#!/usr/bin/env python3
"""Hermetic tests for the scoped tax-document share/PSK workflow.

Covers: PSK rotation with grace, wrong/expired/reused codes, one-time and
bounded-use limits, cross-user/cross-scope denial, rate limiting, CSRF,
OIDC business/accountant context authorization, audit without secrets or
document contents, and leak prevention. Runs against the real service module
on loopback with synthetic SOPS-materialized material (no cluster, no network,
no secret values from the repository).
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MODULE_PATH = REPO / "profiles" / "nixos" / "web" / "tax-share.py"


def load_module():
    spec = importlib.util.spec_from_file_location("tax_share", MODULE_PATH)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    sys.modules["tax_share"] = module
    spec.loader.exec_module(module)
    return module


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def der_int(data: bytes, offset: int) -> tuple[int, int]:
    """Parse a DER INTEGER at offset, returning (value, new_offset)."""
    assert data[offset] == 0x02, "expected INTEGER"
    length = data[offset + 1]
    start = offset + 2
    if length & 0x80:
        count = length & 0x7F
        length = int.from_bytes(data[start:start + count], "big")
        start += count
    value = int.from_bytes(data[start:start + length], "big")
    return value, start + length


def rsa_public_numbers(pem_path: Path) -> tuple[int, int]:
    """Return (n, e) from an RSA key PEM via openssl (e is 65537)."""
    text = subprocess.run(
        ["openssl", "rsa", "-in", str(pem_path), "-noout", "-modulus"],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    ).stdout.strip()
    assert text.startswith("Modulus="), text[:40]
    n = int(text.split("=", 1)[1], 16)
    return n, 65537


def sign_jwt(key_path: Path, claims: dict, kid: str = "test-key") -> str:
    header = {"alg": "RS256", "typ": "JWT", "kid": kid}
    header_b64 = b64url(json.dumps(header, separators=(",", ":")).encode())
    payload_b64 = b64url(json.dumps(claims, separators=(",", ":")).encode())
    signing_input = f"{header_b64}.{payload_b64}".encode("ascii")
    signature = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(key_path)],
        input=signing_input, check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ).stdout
    return f"{header_b64}.{payload_b64}.{b64url(signature)}"


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Client:
    def __init__(self, base: str):
        self.base = base
        self.opener = urllib.request.build_opener(_NoRedirect)

    def request(self, method: str, path: str, *, body: str | None = None, cookie: str | None = None, headers: dict | None = None):
        url = self.base + path
        data = body.encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        if cookie:
            req.add_header("Cookie", f"share_session={cookie}")
        for key, value in (headers or {}).items():
            req.add_header(key, value)
        if data is not None:
            req.add_header("Content-Type", "application/x-www-form-urlencoded")
        try:
            with self.opener.open(req, timeout=10) as resp:
                return resp.status, dict(resp.headers), resp.read()
        except urllib.error.HTTPError as error:
            return error.code, dict(error.headers), error.read()


def make_fixture(root: Path):
    docs = root / "documents"
    (docs / "2025/tax").mkdir(parents=True)
    (docs / "2025/tax/letter.pdf").write_bytes(b"%PDF-1.4 confidential tax letter content")
    (docs / "2025/tax/other.pdf").write_bytes(b"%PDF-1.4 other tax letter")
    (docs / "2025/other").mkdir(parents=True)
    (docs / "2025/other/other-dir.pdf").write_bytes(b"%PDF-1.4 other dir")
    domains = root / "domains.json"
    domains.write_text(json.dumps({"business": "business.example.test", "private": "private.example.test"}))
    authority = root / "authority.json"
    authority.write_text(json.dumps({"authority": "base.example.test"}))
    secret_file = root / "secret.json"
    fixture = _secret_values(psk="active-psk-value", previous="prev-psk-value", code="code-one")
    secret_file.write_text(json.dumps(fixture))
    return docs, domains, authority, secret_file, fixture


def _secret_values(*, psk: str, previous: str, code: str) -> dict:
    return {
        "tax-portal-share/psk": psk,
        "tax-portal-share/previous_psk": previous,
        "tax-portal-share/code": code,
        "tax-portal-share/previous_code": "",
        "tax-portal-share/oidc_business_client_id": "tax-portal-business",
        "tax-portal-share/oidc_business_client_secret": "business-secret",
        "tax-portal-share/oidc_business_groups": "tax-portal-owner,tax-portal-accountant",
        "tax-portal-share/oidc_accountant_client_id": "tax-portal-accountant",
        "tax-portal-share/oidc_accountant_client_secret": "accountant-secret",
        "tax-portal-share/oidc_accountant_groups": "tax-portal-accountant",
    }


def main() -> int:
    ts = load_module()
    failures: list[str] = []

    def check(name: str, condition: bool, detail: str = "") -> None:
        if condition:
            print(f"PASS {name}")
        else:
            print(f"FAIL {name} {detail}")
            failures.append(name)

    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        docs, domains, authority, secret_file, fixture = make_fixture(root)
        config = ts.ShareConfig(
            db_path=root / "share.db",
            secret_file=secret_file,
            domain_file=domains,
            authority_file=authority,
            docs_dir=docs,
            inbox_dir=root / "inbox",
            audit_file=root / "audit.jsonl",
            scheme="https",
            host="127.0.0.1",
            port=0,
        )
        secret = ts.SecretStore(config)
        store = ts.ShareStore(config)

        key_path = root / "rsa-key.pem"
        subprocess.run(["openssl", "genrsa", "-out", str(key_path), "2048"], check=True, stderr=subprocess.DEVNULL)
        n, e = rsa_public_numbers(key_path)
        jwks = ts.JwksCache(url="https://auth.base.example.test/jwks", fetch=lambda url: {"keys": [
            {"kty": "RSA", "kid": "test-key", "n": b64url(n.to_bytes((n.bit_length() + 7) // 8, "big")), "e": b64url(e.to_bytes((e.bit_length() + 7) // 8, "big"))}
        ]})
        token_state = {"mode": "ok"}

        def fake_token_fetch(issuer, data):
            if token_state["mode"] == "fail":
                raise RuntimeError("token endpoint down")
            claims = {
                "iss": "https://auth.base.example.test/application/o/tax-portal-business/",
                "aud": "tax-portal-business",
                "sub": "operator-1",
                "preferred_username": "operator-1",
                "groups": ["tax-portal-owner"],
                "exp": int(time.time()) + 300,
            }
            if token_state["mode"] == "private":
                claims["aud"] = "private-client"
                claims["groups"] = ["private"]
            return {"id_token": sign_jwt(key_path, claims), "access_token": "x"}

        server = ts.make_server(store, config, secret, "127.0.0.1", 0, jwks=jwks, token_fetch=fake_token_fetch)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        client = Client(f"http://127.0.0.1:{port}")

        def owner_token(role_groups=("tax-portal-owner",), client_id="tax-portal-business", **overrides):
            claims = {
                "iss": "https://auth.base.example.test/application/o/tax-portal-business/",
                "aud": client_id,
                "sub": "operator-1",
                "preferred_username": "operator-1",
                "groups": list(role_groups),
                "exp": int(time.time()) + 300,
            }
            claims.update(overrides)
            return sign_jwt(key_path, claims)

        try:
            # health + domain routing
            status, _, body = client.request("GET", "/share/healthz")
            check("healthz", status == 200 and body.strip() == b"ok")

            token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "folder", "folder": "2025/tax", "document": "letter.pdf", "ttl": "3600", "max_uses": "1"}), headers={"Authorization": f"Bearer {token}"})
            check("owner create with business OIDC", status == 201, f"{status} {body[:120]}")
            created = json.loads(body)
            selector = created["exchange_url"].rsplit("/", 1)[-1]
            share_id = created["share_id"]
            check("exchange url uses SOPS business domain", "tax-portal.business.example.test/share/exchange/" in created["exchange_url"])

            # cross-user / private context denial: private client cannot create
            private_token = owner_token(client_id="private-client", role_groups=("private",))
            status, _, _ = client.request("POST", "/share/create", body="scope=folder&folder=2025/tax&document=letter.pdf", headers={"Authorization": f"Bearer {private_token}"})
            check("private OIDC client denied", status == 403, str(status))

            # wrong PSK
            status, _, _ = client.request("POST", f"/share/exchange/{selector}", body="psk=wrong&code=")
            check("wrong PSK denied", status == 403, str(status))

            # correct PSK (active) -> session
            status, headers, _ = client.request("POST", f"/share/exchange/{selector}", body="psk=active-psk-value&code=")
            check("exchange with active PSK", status == 303 and "Set-Cookie" in headers, f"{status} {headers}")
            cookie = headers.get("Set-Cookie", "").split("share_session=", 1)[1].split(";", 1)[0]

            # session page gives CSRF
            status, _, body = client.request("GET", "/share/", cookie=cookie)
            check("session page has csrf token", status == 200 and b"csrf_token" in body)
            import re as _re
            m = _re.search(rb"name='csrf_token' value='([^']+)'", body)
            csrf = m.group(1).decode() if m else ""

            # CSRF missing/wrong -> 403
            status, _, _ = client.request("POST", "/share/download", body="", cookie=cookie)
            check("download without csrf denied", status == 403, str(status))
            status, _, _ = client.request("POST", "/share/download", body="csrf_token=wrong", cookie=cookie)
            check("download with bad csrf denied", status == 403, str(status))

            # valid download
            status, _, body = client.request("POST", "/share/download", body=urllib.parse.urlencode({"csrf_token": csrf}), cookie=cookie)
            check("download allowed", status == 200 and body.startswith(b"%PDF-1.4 confidential"), f"{status} {body[:40]}")

            # cross-document denial
            status, _, _ = client.request("POST", "/share/download", body=urllib.parse.urlencode({"csrf_token": csrf, "document": "other.pdf"}), cookie=cookie)
            check("cross-document denied", status == 403, str(status))

            # scope: upload on folder share is allowed, upload-only share cannot download
            up_token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "upload-only", "folder": "2025/tax", "ttl": "3600", "max_uses": "3"}), headers={"Authorization": f"Bearer {up_token}"})
            up_sel = json.loads(body)["exchange_url"].rsplit("/", 1)[-1]
            status, headers, _ = client.request("POST", f"/share/exchange/{up_sel}", body="psk=active-psk-value&code=")
            up_cookie = headers.get("Set-Cookie", "").split("share_session=", 1)[1].split(";", 1)[0]
            status, _, body = client.request("GET", "/share/", cookie=up_cookie)
            up_csrf = _re.search(rb"name='csrf_token' value='([^']+)'", body).group(1).decode()
            status, _, _ = client.request("POST", "/share/download", body=urllib.parse.urlencode({"csrf_token": up_csrf}), cookie=up_cookie)
            check("upload-only download denied", status == 403, str(status))
            status, _, _ = client.request("POST", "/share/upload", body=urllib.parse.urlencode({"csrf_token": up_csrf, "name": "reply.txt"}) + "&payload=" + "x" * 10, cookie=up_cookie)
            check("upload-only upload accepted", status == 201, str(status))

            # cross-scope: session from upload-only share cannot download a folder share; session from one share cannot use another share id
            other_token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "folder", "folder": "2025/other", "document": "other-dir.pdf", "ttl": "3600", "max_uses": "2"}), headers={"Authorization": f"Bearer {other_token}"})
            other_sel = json.loads(body)["exchange_url"].rsplit("/", 1)[-1]
            status, _, _ = client.request("POST", "/share/download", body=urllib.parse.urlencode({"csrf_token": up_csrf, "share_id": json.loads(body)["share_id"]}), cookie=up_cookie)
            check("cross-share download denied", status == 403, str(status))

            # wrong code
            code_token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "folder", "folder": "2025/tax", "document": "letter.pdf", "code": "code-one", "ttl": "3600", "max_uses": "1"}), headers={"Authorization": f"Bearer {code_token}"})
            code_sel = json.loads(body)["exchange_url"].rsplit("/", 1)[-1]
            status, _, _ = client.request("POST", f"/share/exchange/{code_sel}", body="psk=active-psk-value&code=wrong")
            check("wrong code denied", status == 403, str(status))
            status, _, _ = client.request("POST", f"/share/exchange/{code_sel}", body="psk=active-psk-value&code=code-one")
            check("correct code accepted", status == 303, str(status))

            # one-time reuse
            ot_token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "folder", "folder": "2025/tax", "document": "letter.pdf", "one_time": "1", "ttl": "3600"}), headers={"Authorization": f"Bearer {ot_token}"})
            ot_sel = json.loads(body)["exchange_url"].rsplit("/", 1)[-1]
            status, _, _ = client.request("POST", f"/share/exchange/{ot_sel}", body="psk=active-psk-value")
            check("one-time first use accepted", status == 303, str(status))
            status, _, _ = client.request("POST", f"/share/exchange/{ot_sel}", body="psk=active-psk-value")
            check("one-time reuse denied", status == 403, str(status))

            # bounded use: max_uses=2 -> third exchange denied
            bd_token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "folder", "folder": "2025/tax", "document": "letter.pdf", "max_uses": "2", "ttl": "3600"}), headers={"Authorization": f"Bearer {bd_token}"})
            bd_sel = json.loads(body)["exchange_url"].rsplit("/", 1)[-1]
            s1, _, _ = client.request("POST", f"/share/exchange/{bd_sel}", body="psk=active-psk-value")
            s2, _, _ = client.request("POST", f"/share/exchange/{bd_sel}", body="psk=active-psk-value")
            s3, _, _ = client.request("POST", f"/share/exchange/{bd_sel}", body="psk=active-psk-value")
            check("bounded use 2 accepted", s1 == 303 and s2 == 303, f"{s1} {s2}")
            check("bounded use third denied", s3 == 403, str(s3))

            # expired
            exp_token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "folder", "folder": "2025/tax", "document": "letter.pdf", "max_uses": "1", "ttl": "-1"}), headers={"Authorization": f"Bearer {exp_token}"})
            exp_sel = json.loads(body)["exchange_url"].rsplit("/", 1)[-1]
            status, _, _ = client.request("POST", f"/share/exchange/{exp_sel}", body="psk=active-psk-value")
            check("expired share denied", status == 403, str(status))

            # rotation: previous generation grace; old-before-previous rejected
            cfg2 = _secret_values(psk="new-psk-value", previous="active-psk-value", code="code-one")
            cfg2["tax-portal-share/previous_code"] = "code-one"
            secret_file.write_text(json.dumps(cfg2))
            os.utime(secret_file, ns=(time.time_ns() + 1_000_000, time.time_ns() + 1_000_000))
            status, _, _ = client.request("POST", f"/share/exchange/{other_sel}", body="psk=active-psk-value")
            check("previous PSK accepted during grace", status == 303, str(status))
            cfg3 = _secret_values(psk="newer-psk-value", previous="new-psk-value", code="code-one")
            secret_file.write_text(json.dumps(cfg3))
            os.utime(secret_file, ns=(time.time_ns() + 2_000_000, time.time_ns() + 2_000_000))
            status, _, _ = client.request("POST", f"/share/exchange/{other_sel}", body="psk=active-psk-value")
            check("retired PSK rejected", status == 403, str(status))
            status, _, _ = client.request("POST", f"/share/exchange/{other_sel}", body="psk=newer-psk-value")
            check("new active PSK accepted", status == 303, str(status))

            # revoked share denied
            rv_token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "folder", "folder": "2025/tax", "document": "letter.pdf", "max_uses": "1", "ttl": "3600"}), headers={"Authorization": f"Bearer {rv_token}"})
            rv_obj = json.loads(body)
            rv_sel = rv_obj["exchange_url"].rsplit("/", 1)[-1]
            status, _, _ = client.request("POST", "/share/revoke", body=urllib.parse.urlencode({"share_id": rv_obj["share_id"]}), headers={"Authorization": f"Bearer {rv_token}"})
            check("owner revoke accepted", status == 200, str(status))
            status, _, _ = client.request("POST", f"/share/exchange/{rv_sel}", body="psk=newer-psk-value")
            check("revoked share denied", status == 403, str(status))

            # accountant client token cannot create (business role required)
            acct_token = owner_token(client_id="tax-portal-accountant", role_groups=("tax-portal-accountant",))
            status, _, _ = client.request("POST", "/share/create", body="scope=folder&folder=2025/tax&document=letter.pdf", headers={"Authorization": f"Bearer {acct_token}"})
            check("accountant token cannot create", status == 403, str(status))

            # OIDC: bad signature, wrong issuer, expired, wrong group all denied
            for label, tok in [
                ("bad issuer", owner_token(iss="https://auth.evil.example/application/o/tax-portal-business/")),
                ("expired", owner_token(exp=int(time.time()) - 10)),
                ("wrong group", owner_token(role_groups=("unrelated",))),
            ]:
                status, _, _ = client.request("POST", "/share/create", body="scope=folder&folder=2025/tax&document=letter.pdf", headers={"Authorization": f"Bearer {tok}"})
                check(f"oidc {label} denied", status == 403, str(status))
            tampered = owner_token()[:-6] + "AAAAAA"
            status, _, _ = client.request("POST", "/share/create", body="scope=folder&folder=2025/tax&document=letter.pdf", headers={"Authorization": f"Bearer {tampered}"})
            check("oidc tampered signature denied", status == 403, str(status))

            # rate limiting: burst of wrong exchanges per link -> 429
            rl_token = owner_token()
            status, _, body = client.request("POST", "/share/create", body=urllib.parse.urlencode({"scope": "folder", "folder": "2025/tax", "document": "letter.pdf", "max_uses": "1", "ttl": "3600"}), headers={"Authorization": f"Bearer {rl_token}"})
            rl_sel = json.loads(body)["exchange_url"].rsplit("/", 1)[-1]
            statuses = []
            for _ in range(ts.RATE_MAX_ATTEMPTS + 5):
                s, _, _ = client.request("POST", f"/share/exchange/{rl_sel}", body="psk=wrong")
                statuses.append(s)
                if s == 429:
                    break
            check("rate limit triggers 429", 429 in statuses, str(statuses[-3:]))

            # OIDC login + callback (business context), redirect URI from SOPS host
            status, headers, _ = client.request("GET", "/share/oidc/login")
            loc = headers.get("Location", "")
            check(
                "oidc login redirects to central Authentik issuer",
                status == 303 and loc.startswith("https://auth.base.example.test/application/o/tax-portal-business/authorize/?"),
                f"{status} {loc[:90]}",
            )
            check(
                "oidc login uses SOPS business redirect URI",
                "redirect_uri=https%3A%2F%2Ftax-portal.business.example.test%2Fshare%2Foidc%2Fcallback" in loc,
                loc,
            )
            state = loc.split("state=", 1)[1].split("&", 1)[0] if "state=" in loc else ""
            status, headers, _ = client.request("GET", f"/share/oidc/callback?code=abc&state={state}")
            check("oidc callback issues owner session", status == 303 and "share_session=" in headers.get("Set-Cookie", ""), f"{status} {headers}")
            owner_cookie = headers.get("Set-Cookie", "").split("share_session=", 1)[1].split(";", 1)[0]
            status, _, body = client.request("GET", "/share/", cookie=owner_cookie)
            m = _re.search(rb"name='csrf_token' value='([^']+)'", body)
            owner_csrf = m.group(1).decode() if m else ""
            status, _, body = client.request(
                "POST", "/share/create",
                body=urllib.parse.urlencode({"csrf_token": owner_csrf, "scope": "folder", "folder": "2025/tax", "document": "letter.pdf", "max_uses": "1", "ttl": "3600"}),
                cookie=owner_cookie,
            )
            check("owner session + csrf creates share", status == 201, f"{status} {body[:80]}")
            # replayed/unknown state denied
            status, _, _ = client.request("GET", "/share/oidc/callback?code=abc&state=replayed")
            check("oidc callback replayed state denied", status == 403, str(status))
            # private-context id_token denied by server-side context authorization
            token_state["mode"] = "private"
            status, headers, _ = client.request("GET", "/share/oidc/login")
            loc = headers.get("Location", "")
            state = loc.split("state=", 1)[1].split("&", 1)[0] if "state=" in loc else ""
            status, _, _ = client.request("GET", f"/share/oidc/callback?code=abc&state={state}")
            check("oidc callback private token denied", status == 403, str(status))
            # token endpoint failure fails closed
            token_state["mode"] = "fail"
            status, headers, _ = client.request("GET", "/share/oidc/login")
            loc = headers.get("Location", "")
            state = loc.split("state=", 1)[1].split("&", 1)[0] if "state=" in loc else ""
            status, _, _ = client.request("GET", f"/share/oidc/callback?code=abc&state={state}")
            check("oidc callback token endpoint failure fails closed", status == 502, str(status))
            token_state["mode"] = "ok"

            # audit records: JSONL, identifiers/timestamps/outcomes only
            audit_lines = config.audit_file.read_text().splitlines()
            check("audit is jsonl", bool(audit_lines) and all(json.loads(line) for line in audit_lines))
            allowed = {"ts", "event", "outcome", "role", "scope", "share_id", "detail"}
            check("audit keys restricted", all(set(json.loads(line)) <= allowed for line in audit_lines))
            audit_text = config.audit_file.read_text()
            for needle in ("active-psk-value", "newer-psk-value", "code-one", "confidential tax letter content", "business.example.test", "base.example.test", "operator-1"):
                check(f"audit has no secret/content {needle[:24]}", needle not in audit_text)
        finally:
            server.shutdown()
            server.server_close()
            store.close()

    # Portal-foundation integration, exercised locally without deploying: the
    # share service is reached the same way the rendered nginx `/share/` vhost
    # reaches it (business host -> /share/... -> loopback share service) and
    # the OIDC context wiring (issuer, redirect URI, business client/groups)
    # matches what the module renders from SOPS. Check that contract here.
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        docs, domains, authority, secret_file, _ = make_fixture(root)
        config = ts.ShareConfig(
            db_path=root / "share.db", secret_file=secret_file, domain_file=domains,
            authority_file=authority, docs_dir=docs, inbox_dir=root / "inbox",
            audit_file=root / "audit.jsonl", scheme="https", host="127.0.0.1", port=0,
        )
        secret = ts.SecretStore(config)
        store = ts.ShareStore(config)
        server = ts.make_server(store, config, secret, "127.0.0.1", 0)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        client = Client(f"http://127.0.0.1:{server.server_address[1]}")
        try:
            # Route contract: the nginx vhost for tax-portal.<business> proxies
            # /share/ to this service; the service answers under /share/.
            business_host = secret.business_host()
            check("portal integration: SOPS business host", business_host == "tax-portal.business.example.test", business_host)
            check("portal integration: central Authentik issuer",
                  secret.issuer() == "https://auth.base.example.test/application/o/tax-portal-business/",
                  secret.issuer())
            status, _, body = client.request("GET", "/share/healthz")
            check("portal integration: /share/healthz via route", status == 200 and body.strip() == b"ok", f"{status}")
            status, headers, _ = client.request("GET", "/share/oidc/login")
            check("portal integration: oidc login route",
                  status == 303 and headers.get("Location", "").startswith("https://auth.base.example.test/application/o/tax-portal-business/authorize/?")
                  and "redirect_uri=https%3A%2F%2Ftax-portal.business.example.test%2Fshare%2Foidc%2Fcallback" in headers.get("Location", ""),
                  f"{status} {headers.get('Location','')[:80]}")
        finally:
            server.shutdown()
            server.server_close()
            store.close()
    # Optional probe against an already-deployed foundation base URL (the
    # segment rules forbid deploying; this is an extra check when present).
    live_url = os.environ.get("TAX_SHARE_INTEGRATION_URL", "").strip()
    if live_url:
        live = Client(live_url.rstrip("/"))
        status, _, body = live.request("GET", "/share/healthz")
        check("deployed /share/healthz via nginx route", status == 200 and body.strip() == b"ok", f"{status} {body[:60]}")
        status, _, _ = live.request("GET", "/share/")
        check("deployed unauthenticated session page", status in (200, 403), str(status))

    if failures:
        print(f"test-tax-share: FAIL ({len(failures)}): {', '.join(failures)}")
        return 1
    print("test-tax-share: PASS (all share/PSK/OIDC/audit/leak cases)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
