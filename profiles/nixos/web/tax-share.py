#!/usr/bin/env python3
"""Scoped tax-document share/PSK service for the accountant workflow.

Companion of the business-context tax portal (``ctx-business``): a share links
one portal folder/document to the operator share PSK held in SOPS
(``secrets/tax-portal-share.yaml``, active + previous generation for grace)
and an optional per-share code. The business root domain, the central
Authentik authority/issuer, the business/accountant OIDC client ids, secrets
and groups and the PSK generations are resolved at runtime from
SOPS-materialized files (``/run/secrets/...``) and are never hardcoded,
logged, written to audit rows or placed in pages.

The service enforces server-side, on every request:

  * PSK verification with constant-time compare and previous-generation grace
  * expiry, one-time and bounded-use counters
  * upload-only / folder scope and cross-document, cross-folder denial
  * per-principal and per-link rate limiting (HTTP 429)
  * CSRF tokens on every mutating action
  * business/accountant OIDC context authorization: a bearer access token is
    verified against the Authentik JWKS (RS256), issuer
    ``https://auth.<authority>/application/o/<slug>/``, audience = the
    business or accountant client id, expiry/nbf, and the matching business
    or accountant group. A private/unknown client or group is denied.
  * JSONL audit records contain identifiers/timestamps/outcomes only.

The SOPS-materialized secret file is re-read when its mtime changes, so
``scripts/rekey tax-portal rotate`` takes effect at runtime without a restart.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import html
import http.client
import json
import os
import re
import secrets
import sqlite3
import sys
import tempfile
import threading
import time
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlencode, urlsplit

DOMAIN_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$")
ROLE_OWNER = "owner"
ROLE_ACCOUNTANT = "accountant"
SCOPES = {"upload-only", "folder"}
SESSION_TTL_SECONDS = 2 * 3600
CSRF_TTL_SECONDS = 2 * 3600
RATE_WINDOW_SECONDS = 60
RATE_MAX_ATTEMPTS = 20
MAX_CODE_LENGTH = 128
MAX_PSK_LENGTH = 256
MAX_UPLOAD_BYTES = 16 * 1024 * 1024
AUDIT_FIELDS = ("role", "scope", "share_id", "detail")

SCHEMA = """
CREATE TABLE IF NOT EXISTS shares (
  share_id TEXT PRIMARY KEY,
  owner TEXT NOT NULL,
  scope TEXT NOT NULL,
  folder TEXT NOT NULL,
  document TEXT NOT NULL,
  selector TEXT UNIQUE NOT NULL,
  code_hash TEXT,
  expires_at INTEGER NOT NULL,
  max_uses INTEGER NOT NULL,
  uses INTEGER NOT NULL DEFAULT 0,
  one_time INTEGER NOT NULL DEFAULT 0,
  created_at INTEGER NOT NULL,
  revoked_at INTEGER
);
CREATE TABLE IF NOT EXISTS share_sessions (
  session_hash TEXT PRIMARY KEY,
  share_id TEXT,
  role TEXT NOT NULL,
  subject TEXT,
  scope TEXT,
  folder TEXT,
  expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS csrf_tokens (
  token_hash TEXT PRIMARY KEY,
  session_hash TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS rate_limits (
  bucket TEXT PRIMARY KEY,
  window_start INTEGER NOT NULL,
  attempts INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS oidc_states (
  state_hash TEXT PRIMARY KEY,
  expires_at INTEGER NOT NULL
);
"""


class TaxShareError(RuntimeError):
    pass


def token_hash(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def constant_time_match(candidate: str, expected: str) -> bool:
    if not candidate or not expected:
        return False
    return hmac.compare_digest(token_hash(candidate), expected)


def safe_domain(value: str) -> bool:
    return (
        bool(value)
        and "." in value
        and not value.endswith(".invalid")
        and DOMAIN_RE.match(value) is not None
        and ".." not in value
    )


def normalize_scope(value: str) -> str:
    value = (value or "").strip().lower()
    if value not in SCOPES:
        raise TaxShareError(f"invalid share scope: {value!r}")
    return value


def normalize_relpath(value: str, *, field: str) -> str:
    value = (value or "").strip()
    if not value or value.startswith("/") or ".." in value.split("/") or "\\" in value:
        raise TaxShareError(f"invalid share {field}: {value!r}")
    parts = [p for p in value.split("/") if p not in ("", ".")]
    if not parts:
        raise TaxShareError(f"invalid share {field}: {value!r}")
    return "/".join(parts)


def bounded_uses(one_time: bool, max_uses: int) -> int:
    if one_time:
        return 1
    if max_uses is None or max_uses <= 0:
        raise TaxShareError("bounded share requires max_uses > 0 (or one-time)")
    return int(max_uses)


def parse_groups(value: str) -> set[str]:
    return {item.strip() for item in (value or "").split(",") if item.strip()}


@dataclass
class ShareConfig:
    db_path: Path
    secret_file: Path
    domain_file: Path
    authority_file: Path
    docs_dir: Path
    inbox_dir: Path
    audit_file: Path
    scheme: str = "https"
    host: str = "127.0.0.1"
    port: int = 8092


# --------------------------------------------------------------------------
# SOPS-materialized runtime configuration (re-read on mtime change)
# --------------------------------------------------------------------------
class SecretStore:
    """Resolve runtime SOPS material; never logs or returns it to callers."""

    def __init__(self, config: ShareConfig):
        self.config = config
        self._lock = threading.Lock()
        self._mtime = None
        self._secret: dict = {}
        self._domains_mtime = None
        self._domains: dict = {}
        self._authority_mtime = None
        self._authority: dict = {}

    @staticmethod
    def _load_json(path: Path) -> dict:
        try:
            if not path.is_file() or path.stat().st_size == 0:
                return {}
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return {}
        return data if isinstance(data, dict) else {}

    @staticmethod
    def _mtime_ns(path: Path):
        try:
            return path.stat().st_mtime_ns
        except OSError:
            return None

    def _secret_data(self) -> dict:
        path = self.config.secret_file
        mtime = self._mtime_ns(path)
        with self._lock:
            if mtime != self._mtime:
                self._mtime = mtime
                self._secret = self._load_json(path) if mtime is not None else {}
            return dict(self._secret)

    def _domain_data(self) -> dict:
        path = self.config.domain_file
        mtime = self._mtime_ns(path)
        with self._lock:
            if mtime != self._domains_mtime:
                self._domains_mtime = mtime
                self._domains = self._load_json(path) if mtime is not None else {}
            return dict(self._domains)

    def _authority_data(self) -> dict:
        path = self.config.authority_file
        mtime = self._mtime_ns(path)
        with self._lock:
            if mtime != self._authority_mtime:
                self._authority_mtime = mtime
                self._authority = self._load_json(path) if mtime is not None else {}
            return dict(self._authority)

    def get(self, key: str) -> str:
        value = self._secret_data().get(key)
        return value.strip() if isinstance(value, str) else ""

    def psk_candidates(self) -> list[str]:
        data = self._secret_data()
        out = []
        for key in ("tax-portal-share/psk", "tax-portal-share/previous_psk"):
            value = data.get(key)
            if isinstance(value, str) and value.strip():
                out.append(value.strip())
        return out

    def code_candidates(self) -> list[str]:
        data = self._secret_data()
        out = []
        for key in ("tax-portal-share/code", "tax-portal-share/previous_code"):
            value = data.get(key)
            if isinstance(value, str) and value.strip():
                out.append(value.strip())
        return out

    def business_host(self) -> str:
        """SOPS-derived business portal host or '' (fail-closed)."""
        business = str(self._domain_data().get("business", "")).strip().lower().rstrip(".")
        if not safe_domain(business):
            return ""
        return f"tax-portal.{business}"

    def authority(self) -> str:
        value = self._authority_data().get("authority")
        if isinstance(value, str) and value.strip():
            value = value.strip().lower().rstrip(".")
            return value if safe_domain(value) else ""
        # Fallback: the central Authentik authority is the base domain of the
        # SOPS-derived business context domain (`business.<base>`).
        business = str(self._domain_data().get("business", "")).strip().lower().rstrip(".")
        if business.startswith("business."):
            base = business[len("business."):]
            if safe_domain(base):
                return base
        return ""

    def issuer(self) -> str:
        explicit = self.get("tax-portal-share/authentik_issuer")
        if explicit:
            return explicit.rstrip("/")
        authority = self.authority()
        if not authority:
            return ""
        slug = self.get("tax-portal-share/oidc_business_slug") or "tax-portal-business"
        return f"https://auth.{authority}/application/o/{slug}/"

    def jwks_url(self) -> str:
        authority = self.authority()
        if not authority:
            return ""
        slug = self.get("tax-portal-share/oidc_business_slug") or "tax-portal-business"
        return f"https://auth.{authority}/application/o/{slug}/jwks/"

    def client(self, role: str) -> dict:
        prefix = "oidc_business" if role == "business" else "oidc_accountant"
        return {
            "client_id": self.get(f"tax-portal-share/{prefix}_client_id"),
            "client_secret": self.get(f"tax-portal-share/{prefix}_client_secret"),
            "groups": parse_groups(self.get(f"tax-portal-share/{prefix}_groups")),
        }


# --------------------------------------------------------------------------
# RS256 OIDC verification (stdlib only; JWKS cached)
# --------------------------------------------------------------------------
def _b64url_decode(part: str) -> bytes:
    pad = "=" * (-len(part) % 4)
    return base64.urlsafe_b64decode(part + pad)


def rsa_verify_rs256(jwk: dict, signing_input: bytes, signature: bytes) -> bool:
    """Verify an RS256 JWS signature against a JWK (n/e) with stdlib math."""
    try:
        n = int.from_bytes(_b64url_decode(jwk["n"]), "big")
        e = int.from_bytes(_b64url_decode(jwk["e"]), "big")
        k = (n.bit_length() + 7) // 8
        if len(signature) != k:
            return False
        s = int.from_bytes(signature, "big")
        if s >= n:
            return False
        m = pow(s, e, n).to_bytes(k, "big")
        digest_info = bytes.fromhex("3031300d060960864801650304020105000420")
        digest = hashlib.sha256(signing_input).digest()
        expected = b"\x00\x01" + b"\xff" * (k - 3 - len(digest_info) - len(digest)) + b"\x00" + digest_info + digest
        return hmac.compare_digest(m, expected)
    except (KeyError, ValueError, TypeError):
        return False


class JwksCache:
    def __init__(self, url: str = "", ttl: int = 300, fetch=None):
        self.url = url
        self.ttl = ttl
        self._fetch_fn = fetch
        self._keys: list[dict] = []
        self._at = 0.0
        self._lock = threading.Lock()

    def set_url(self, url: str) -> None:
        if url != self.url:
            self.url = url
            self._keys = []
            self._at = 0.0

    def keys(self):
        with self._lock:
            now = time.time()
            if self._keys and now - self._at < self.ttl:
                return list(self._keys)
            if not self.url:
                return []
            fetcher = self._fetch_fn or self._fetch
            try:
                data = fetcher(self.url)
                self._keys = [k for k in data.get("keys", []) if k.get("kty") == "RSA"]
                self._at = now
            except Exception:
                self._keys = []
            return list(self._keys)

    @staticmethod
    def _fetch(url: str) -> dict:
        parsed = urlsplit(url)
        if parsed.scheme != "https" or not parsed.hostname:
            raise TaxShareError("jwks url must be https")
        conn = http.client.HTTPSConnection(parsed.hostname, parsed.port or 443, timeout=5)
        try:
            path = parsed.path or "/"
            if parsed.query:
                path += "?" + parsed.query
            conn.request("GET", path, headers={"Accept": "application/json"})
            resp = conn.getresponse()
            body = resp.read(1 << 20)
            if resp.status != 200:
                raise TaxShareError(f"jwks fetch status {resp.status}")
            return json.loads(body.decode("utf-8"))
        finally:
            conn.close()


def oidc_token_fetch(issuer: str, data: dict) -> dict:
    """Exchange an authorization code at the Authentik token endpoint (HTTPS)."""
    url = issuer.rstrip("/") + "/token/"
    parsed = urlsplit(url)
    if parsed.scheme != "https" or not parsed.hostname:
        raise TaxShareError("token endpoint must be https")
    body = "&".join(f"{k}={v}" for k, v in data.items()).encode()
    conn = http.client.HTTPSConnection(parsed.hostname, parsed.port or 443, timeout=10)
    try:
        conn.request("POST", parsed.path or "/", body=body, headers={
            "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json"})
        resp = conn.getresponse()
        raw = resp.read(1 << 20)
        if resp.status != 200:
            raise TaxShareError(f"token endpoint status {resp.status}")
        return json.loads(raw.decode("utf-8"))
    finally:
        conn.close()


def verify_oidc_token(token: str, *, secret: SecretStore, jwks: JwksCache, now: int | None = None) -> str | None:
    """Return 'business' or 'accountant' when the bearer token is valid."""
    if not token or token.count(".") != 2:
        return None
    header_b64, payload_b64, sig_b64 = token.split(".")
    try:
        header = json.loads(_b64url_decode(header_b64))
        claims = json.loads(_b64url_decode(payload_b64))
        signature = _b64url_decode(sig_b64)
    except (ValueError, json.JSONDecodeError):
        return None
    if not isinstance(header, dict) or header.get("alg") != "RS256":
        return None
    issuer = secret.issuer()
    if not issuer or str(claims.get("iss", "")) != issuer:
        return None
    current = int(time.time() if now is None else now)
    exp = claims.get("exp")
    if not isinstance(exp, int) or exp <= current:
        return None
    nbf = claims.get("nbf")
    if isinstance(nbf, int) and nbf > current + 60:
        return None
    signing_input = f"{header_b64}.{payload_b64}".encode("ascii")
    keys = jwks.keys()
    kid = header.get("kid")
    if kid:
        keys = [k for k in keys if k.get("kid") == kid]
    if not any(rsa_verify_rs256(key, signing_input, signature) for key in keys):
        return None
    aud = claims.get("aud")
    audiences = aud if isinstance(aud, list) else [aud]
    groups = claims.get("groups") or []
    if isinstance(groups, str):
        groups = [g.strip() for g in groups.split(",") if g.strip()]
    groups_set = {str(g) for g in groups}
    business = secret.client("business")
    accountant = secret.client("accountant")
    if business["client_id"] and business["client_id"] in audiences and groups_set & business["groups"]:
        return "business"
    if accountant["client_id"] and accountant["client_id"] in audiences and groups_set & accountant["groups"]:
        return "accountant"
    return None


# --------------------------------------------------------------------------
# Store
# --------------------------------------------------------------------------
class ShareStore:
    def __init__(self, config: ShareConfig):
        self.config = config
        config.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.lock = threading.RLock()
        self.conn = sqlite3.connect(str(config.db_path), timeout=10, check_same_thread=False)
        self.conn.row_factory = sqlite3.Row
        self.conn.executescript(SCHEMA)
        config.audit_file.parent.mkdir(parents=True, exist_ok=True)

    def close(self) -> None:
        with self.lock:
            self.conn.close()

    def audit(self, event: str, outcome: str, **fields: str | None) -> None:
        record = {"ts": int(time.time()), "event": event, "outcome": outcome}
        for key in AUDIT_FIELDS:
            value = fields.get(key)
            if value is not None:
                record[key] = str(value)
        line = json.dumps(record, sort_keys=True) + "\n"
        with self.lock:
            with open(self.config.audit_file, "a", encoding="utf-8") as handle:
                handle.write(line)

    def rate_limit(self, bucket: str, now: int | None = None) -> bool:
        now = int(time.time() if now is None else now)
        window = now // RATE_WINDOW_SECONDS
        with self.lock:
            row = self.conn.execute(
                "SELECT window_start, attempts FROM rate_limits WHERE bucket=?", (bucket,)
            ).fetchone()
            if row is None or row["window_start"] != window:
                self.conn.execute(
                    "INSERT INTO rate_limits(bucket, window_start, attempts) VALUES (?,?,1) "
                    "ON CONFLICT(bucket) DO UPDATE SET window_start=excluded.window_start, attempts=1",
                    (bucket, window),
                )
                self.conn.commit()
                return True
            attempts = row["attempts"] + 1
            self.conn.execute("UPDATE rate_limits SET attempts=? WHERE bucket=?", (attempts, bucket))
            self.conn.commit()
            return attempts <= RATE_MAX_ATTEMPTS

    def create_share(
        self,
        *,
        owner: str,
        scope: str,
        folder: str,
        document: str,
        code: str | None,
        ttl_seconds: int,
        max_uses: int,
        one_time: bool,
    ) -> tuple[str, str]:
        scope = normalize_scope(scope)
        folder = normalize_relpath(folder, field="folder")
        if document:
            document = normalize_relpath(document, field="document")
        uses = bounded_uses(one_time, max_uses)
        if code is not None and (not code or len(code) > MAX_CODE_LENGTH):
            raise TaxShareError("share code is invalid")
        share_id = secrets.token_urlsafe(12)
        selector = secrets.token_urlsafe(12)
        now = int(time.time())
        with self.lock:
            self.conn.execute(
                "INSERT INTO shares(share_id, owner, scope, folder, document, selector, code_hash, "
                "expires_at, max_uses, uses, one_time, created_at, revoked_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,NULL)",
                (
                    share_id,
                    owner,
                    scope,
                    folder,
                    document or "",
                    selector,
                    token_hash(code) if code else None,
                    now + int(ttl_seconds),
                    uses,
                    0,
                    1 if one_time else 0,
                    now,
                ),
            )
            self.conn.commit()
        self.audit("share_created", "ok", role=ROLE_OWNER, scope=scope, share_id=share_id)
        return share_id, selector

    def get_share(self, share_id: str):
        with self.lock:
            return self.conn.execute("SELECT * FROM shares WHERE share_id=?", (share_id,)).fetchone()

    def get_share_by_selector(self, selector: str):
        with self.lock:
            return self.conn.execute("SELECT * FROM shares WHERE selector=?", (selector,)).fetchone()

    def list_shares(self, owner: str):
        with self.lock:
            return self.conn.execute(
                "SELECT share_id, owner, scope, folder, document, selector, expires_at, max_uses, uses, "
                "one_time, created_at, revoked_at FROM shares WHERE owner=? AND revoked_at IS NULL ORDER BY created_at",
                (owner,),
            ).fetchall()

    def revoke_share(self, share_id: str, owner: str | None = None) -> bool:
        with self.lock:
            if owner is None:
                changed = self.conn.execute(
                    "UPDATE shares SET revoked_at=? WHERE share_id=? AND revoked_at IS NULL",
                    (int(time.time()), share_id),
                ).rowcount
            else:
                changed = self.conn.execute(
                    "UPDATE shares SET revoked_at=? WHERE share_id=? AND owner=? AND revoked_at IS NULL",
                    (int(time.time()), share_id, owner),
                ).rowcount
            self.conn.commit()
        self.audit("share_revoked", "ok" if changed else "denied", role=ROLE_OWNER, share_id=share_id)
        return changed > 0

    def exchange(self, selector: str, psk: str, code: str, secret: SecretStore) -> dict | None:
        if not selector or not psk:
            self.audit("share_exchange", "denied", detail="missing")
            return None
        if not any(constant_time_match(psk, token_hash(value)) for value in secret.psk_candidates()):
            self.audit("share_exchange", "denied", detail="psk")
            return None
        now = int(time.time())
        with self.lock:
            row = self.get_share_by_selector(selector)
            if row is None:
                self.audit("share_exchange", "denied", detail="unknown")
                return None
            share_id = row["share_id"]
            if row["revoked_at"] is not None:
                self.audit("share_exchange", "denied", scope=row["scope"], share_id=share_id, detail="revoked")
                return None
            if row["expires_at"] <= now:
                self.audit("share_exchange", "denied", scope=row["scope"], share_id=share_id, detail="expired")
                return None
            if row["uses"] >= row["max_uses"]:
                self.audit("share_exchange", "denied", scope=row["scope"], share_id=share_id, detail="exhausted")
                return None
            if row["code_hash"]:
                codes = secret.code_candidates()
                code_ok = bool(code) and constant_time_match(code, row["code_hash"]) and (
                    not codes or any(constant_time_match(code, token_hash(c)) for c in codes)
                )
                if not code_ok:
                    self.audit("share_exchange", "denied", scope=row["scope"], share_id=share_id, detail="code")
                    return None
            token = secrets.token_urlsafe(32)
            expires_at = now + SESSION_TTL_SECONDS
            cur = self.conn.execute(
                "UPDATE shares SET uses=uses+1 WHERE share_id=? AND uses < max_uses AND revoked_at IS NULL",
                (share_id,),
            )
            if cur.rowcount != 1:
                self.conn.rollback()
                self.audit("share_exchange", "denied", scope=row["scope"], share_id=share_id, detail="exhausted")
                return None
            self.conn.execute(
                "INSERT INTO share_sessions(session_hash, share_id, role, subject, scope, folder, expires_at) "
                "VALUES (?,?,?,?,?,?,?)",
                (token_hash(token), share_id, ROLE_ACCOUNTANT, None, row["scope"], row["folder"], expires_at),
            )
            if row["one_time"]:
                self.conn.execute("UPDATE shares SET revoked_at=? WHERE share_id=?", (now, share_id))
            self.conn.commit()
        self.audit("share_exchange", "allowed", role=ROLE_ACCOUNTANT, scope=row["scope"], share_id=share_id)
        return {
            "token": token,
            "share_id": share_id,
            "scope": row["scope"],
            "folder": row["folder"],
            "document": row["document"],
        }

    def issue_owner_session(self, subject: str) -> str:
        token = secrets.token_urlsafe(32)
        with self.lock:
            self.conn.execute(
                "INSERT INTO share_sessions(session_hash, share_id, role, subject, scope, folder, expires_at) "
                "VALUES (?,?,?,?,?,?,?)",
                (token_hash(token), None, ROLE_OWNER, subject, None, None, int(time.time()) + SESSION_TTL_SECONDS),
            )
            self.conn.commit()
        return token

    def get_session(self, token: str):
        if not token:
            return None
        with self.lock:
            row = self.conn.execute(
                "SELECT * FROM share_sessions WHERE session_hash=?", (token_hash(token),)
            ).fetchone()
        if row is None or row["expires_at"] < int(time.time()):
            return None
        return row

    def issue_oidc_state(self) -> str:
        state = secrets.token_urlsafe(24)
        with self.lock:
            self.conn.execute(
                "INSERT INTO oidc_states(state_hash, expires_at) VALUES (?,?)",
                (token_hash(state), int(time.time()) + 600),
            )
            self.conn.commit()
        return state

    def consume_oidc_state(self, state: str) -> bool:
        if not state:
            return False
        with self.lock:
            cur = self.conn.execute(
                "DELETE FROM oidc_states WHERE state_hash=? AND expires_at >= ?",
                (token_hash(state), int(time.time())),
            )
            self.conn.commit()
            return cur.rowcount == 1

    def issue_csrf(self, session_hash: str) -> str:
        token = secrets.token_urlsafe(24)
        with self.lock:
            self.conn.execute(
                "INSERT INTO csrf_tokens(token_hash, session_hash, expires_at) VALUES (?,?,?)",
                (token_hash(token), session_hash, int(time.time()) + CSRF_TTL_SECONDS),
            )
            self.conn.commit()
        return token

    def check_csrf(self, token: str, session_hash: str) -> bool:
        if not token or not session_hash:
            return False
        with self.lock:
            row = self.conn.execute(
                "SELECT session_hash, expires_at FROM csrf_tokens WHERE token_hash=?", (token_hash(token),)
            ).fetchone()
        return (
            row is not None
            and row["expires_at"] >= int(time.time())
            and hmac.compare_digest(row["session_hash"], session_hash)
        )


# --------------------------------------------------------------------------
# HTTP
# --------------------------------------------------------------------------
def _page(title: str, body: str) -> str:
    return (
        "<!doctype html><html><head><meta charset='utf-8'>"
        f"<title>{html.escape(title)}</title></head><body>{body}</body></html>"
    )


def _cookie_value(header: str | None, name: str) -> str:
    if not header:
        return ""
    for part in header.split(";"):
        key, _, value = part.strip().partition("=")
        if key == name:
            return value
    return ""


def build_handler(store: ShareStore, config: ShareConfig, secret: SecretStore, jwks: JwksCache | None = None, token_fetch=None):
    jwks = jwks or JwksCache()
    token_fetch = token_fetch or oidc_token_fetch

    class Handler(BaseHTTPRequestHandler):
        server_version = "tax-share"
        sys_version = ""

        def log_message(self, fmt: str, *args) -> None:  # never log request line/values
            return

        def _send(
            self,
            status: int,
            body: bytes,
            content_type: str = "text/plain; charset=utf-8",
            headers: dict | None = None,
        ) -> None:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            for key, value in (headers or {}).items():
                self.send_header(key, value)
            self.end_headers()
            self.wfile.write(body)

        def _peer(self) -> str:
            return self.client_address[0] if self.client_address else "unknown"

        def _bearer_claims(self) -> dict | None:
            header = self.headers.get("Authorization", "")
            if not header.startswith("Bearer "):
                return None
            token = header[len("Bearer "):].strip()
            jwks.set_url(secret.jwks_url())
            role = verify_oidc_token(token, secret=secret, jwks=jwks)
            if role is None:
                return None
            try:
                payload = json.loads(_b64url_decode(token.split(".")[1]))
            except (ValueError, json.JSONDecodeError, IndexError):
                payload = {}
            subject = str(payload.get("preferred_username") or payload.get("sub") or role)
            return {"role": role, "subject": subject}

        def _session(self):
            cookie = _cookie_value(self.headers.get("Cookie"), "share_session")
            return cookie, store.get_session(cookie)

        def _read_body(self) -> bytes:
            try:
                length = int(self.headers.get("Content-Length", "0") or "0")
            except ValueError:
                return b""
            if length < 0 or length > MAX_UPLOAD_BYTES * 2:
                return b""
            return self.rfile.read(length)

        def _form(self, raw: bytes | None = None) -> dict[str, str]:
            body = (self._read_body() if raw is None else raw).decode("utf-8", "replace")
            parsed = parse_qs(body, keep_blank_values=True)
            return {k: v[0] for k, v in parsed.items()}

        def do_GET(self) -> None:  # noqa: N802
            path = urlsplit(self.path).path
            if path == "/share/healthz":
                self._send(200, b"ok\n")
                return
            if path in ("/share", "/share/"):
                cookie, session = self._session()
                if session is None:
                    self._send(200, _page("Tax share", "<p>Share exchange required.</p>").encode())
                    return
                csrf = store.issue_csrf(token_hash(cookie))
                form = (
                    f"<input type='hidden' name='csrf_token' value='{html.escape(csrf)}'>"
                    "<button name='action' value='download'>Download</button>"
                    "<button name='action' value='upload'>Upload</button>"
                )
                self._send(200, _page("Tax share", f"<form method='post'>{form}</form>").encode(), "text/html; charset=utf-8")
                return
            if path == "/share/oidc/login":
                issuer = secret.issuer()
                host = secret.business_host()
                if not issuer or not host:
                    self._send(503, b"oidc not configured from SOPS\n")
                    return
                state = store.issue_oidc_state()
                query = urlencode({
                    "client_id": secret.client("business")["client_id"],
                    "response_type": "code",
                    "scope": "openid profile email groups",
                    "redirect_uri": f"https://{host}/share/oidc/callback",
                    "state": state,
                })
                self._send(303, b"", headers={"Location": f"{issuer}authorize/?{query}"})
                return
            if path == "/share/oidc/callback":
                parsed = parse_qs(urlsplit(self.path).query, keep_blank_values=True)
                code = parsed.get("code", [""])[0]
                state = parsed.get("state", [""])[0]
                issuer = secret.issuer()
                host = secret.business_host()
                if not code or not issuer or not host or not store.consume_oidc_state(state):
                    store.audit("oidc_callback", "denied", detail="invalid")
                    self._send(403, b"denied\n")
                    return
                business = secret.client("business")
                try:
                    tokens = token_fetch(issuer, {
                        "grant_type": "authorization_code",
                        "code": code,
                        "redirect_uri": f"https://{host}/share/oidc/callback",
                        "client_id": business["client_id"],
                        "client_secret": business["client_secret"],
                    })
                except Exception:
                    store.audit("oidc_callback", "denied", detail="token_endpoint")
                    self._send(502, b"token exchange failed\n")
                    return
                id_token = tokens.get("id_token", "") if isinstance(tokens, dict) else ""
                jwks.set_url(secret.jwks_url())
                role = verify_oidc_token(id_token, secret=secret, jwks=jwks)
                if role != "business":
                    store.audit("oidc_callback", "denied", detail="context")
                    self._send(403, b"denied\n")
                    return
                try:
                    subject = str(json.loads(_b64url_decode(id_token.split(".")[1])).get("preferred_username") or role)
                except Exception:
                    subject = role
                session = store.issue_owner_session(subject)
                store.audit("oidc_callback", "allowed", role=ROLE_OWNER)
                cookie = f"share_session={session}; Path=/share; HttpOnly; SameSite=Strict"
                self._send(303, b"", headers={"Location": "/share/", "Set-Cookie": cookie})
                return
            if path.startswith("/share/exchange/"):
                selector = unquote(path[len("/share/exchange/"):])
                if not selector:
                    self._send(404, b"not found\n")
                    return
                self._send(
                    200,
                    _page(
                        "Tax share",
                        "<form method='post'><input name='psk' type='password'>"
                        "<input name='code'><button>Open</button></form>",
                    ).encode(),
                    "text/html; charset=utf-8",
                )
                return
            self._send(404, b"not found\n")

        def do_POST(self) -> None:  # noqa: N802
            path = urlsplit(self.path).path
            peer = self._peer()
            raw = self._read_body()
            if path.startswith("/share/exchange/"):
                selector = unquote(path[len("/share/exchange/"):])
                if not store.rate_limit(f"exchange-peer:{peer}"):
                    store.audit("share_exchange", "denied", detail="rate_limit")
                    self._send(429, b"too many attempts\n")
                    return
                if not store.rate_limit(f"exchange-link:{selector}"):
                    store.audit("share_exchange", "denied", detail="rate_limit")
                    self._send(429, b"too many attempts\n")
                    return
                form = self._form(raw)
                result = store.exchange(selector, form.get("psk", ""), form.get("code", ""), secret)
                if result is None:
                    self._send(403, b"denied\n")
                    return
                cookie = f"share_session={result['token']}; Path=/share; HttpOnly; SameSite=Strict"
                self._send(303, b"", headers={"Location": "/share/", "Set-Cookie": cookie})
                return
            if path in ("/share/revoke", "/share/create"):
                claims = self._bearer_claims()
                form = self._form(raw)
                if claims is not None and claims["role"] == "business":
                    owner_session = {"role": ROLE_OWNER, "subject": claims["subject"], "share_id": None}
                else:
                    # OIDC login session (business-only) also authorizes owner
                    # actions when the per-session CSRF token is present.
                    cookie, oidc_session = self._session()
                    if oidc_session is None or oidc_session["role"] != ROLE_OWNER:
                        store.audit("share_owner_action", "denied", detail="context")
                        self._send(403, b"denied\n")
                        return
                    if not store.check_csrf(form.get("csrf_token", ""), token_hash(cookie)):
                        store.audit("share_owner_action", "denied", role=ROLE_OWNER, detail="csrf")
                        self._send(403, b"csrf failure\n")
                        return
                    owner_session = {"role": ROLE_OWNER, "subject": oidc_session["subject"] or ROLE_OWNER, "share_id": None}
                if path == "/share/revoke":
                    self._revoke(owner_session, form, peer)
                    return
                self._create(owner_session, form)
                return
            cookie, session = self._session()
            form = self._form(raw)
            if session is None:
                store.audit("share_action", "denied", detail="unauthenticated")
                self._send(403, b"denied\n")
                return
            if not store.check_csrf(form.get("csrf_token", ""), token_hash(cookie)):
                store.audit("share_action", "denied", role=session["role"], detail="csrf")
                self._send(403, b"csrf failure\n")
                return
            if path == "/share/download":
                self._download(session, form, peer)
                return
            if path == "/share/upload":
                self._upload(session, form, raw, peer)
                return
            self._send(404, b"not found\n")

        def _download(self, session, form: dict[str, str], peer: str) -> None:
            if not store.rate_limit(f"download:{session['subject'] or session['share_id'] or peer}"):
                store.audit("share_download", "denied", role=session["role"], detail="rate_limit")
                self._send(429, b"too many attempts\n")
                return
            share_id = session["share_id"] or form.get("share_id", "")
            row = store.get_share(share_id) if share_id else None
            if row is None or row["revoked_at"] is not None or row["expires_at"] <= int(time.time()):
                store.audit("share_download", "denied", role=session["role"], detail="unavailable")
                self._send(403, b"denied\n")
                return
            if row["scope"] != "folder":
                store.audit("share_download", "denied", role=session["role"], scope=row["scope"], share_id=row["share_id"], detail="scope")
                self._send(403, b"denied\n")
                return
            if session["role"] == ROLE_ACCOUNTANT and row["folder"] != (session["folder"] or ""):
                store.audit("share_download", "denied", role=session["role"], scope=row["scope"], share_id=row["share_id"], detail="folder")
                self._send(403, b"denied\n")
                return
            requested_doc = form.get("document", "")
            if requested_doc and requested_doc != row["document"]:
                store.audit("share_download", "denied", role=session["role"], scope=row["scope"], share_id=row["share_id"], detail="document")
                self._send(403, b"denied\n")
                return
            rel = row["document"] or form.get("document", "")
            try:
                rel = normalize_relpath(rel, field="document")
            except TaxShareError:
                self._send(404, b"not found\n")
                return
            target = config.docs_dir / row["folder"] / rel
            if not target.is_file():
                store.audit("share_download", "denied", role=session["role"], scope=row["scope"], share_id=row["share_id"], detail="missing")
                self._send(404, b"not found\n")
                return
            data = target.read_bytes()
            store.audit("share_download", "allowed", role=session["role"], scope=row["scope"], share_id=row["share_id"])
            self._send(200, data, "application/octet-stream")

        def _upload(self, session, form: dict[str, str], raw: bytes, peer: str) -> None:
            if not store.rate_limit(f"upload:{session['subject'] or session['share_id'] or peer}"):
                store.audit("share_upload", "denied", role=session["role"], detail="rate_limit")
                self._send(429, b"too many attempts\n")
                return
            share_id = session["share_id"] or form.get("share_id", "")
            row = store.get_share(share_id) if share_id else None
            if row is None or row["revoked_at"] is not None or row["expires_at"] <= int(time.time()):
                store.audit("share_upload", "denied", role=session["role"], detail="unavailable")
                self._send(403, b"denied\n")
                return
            if row["scope"] not in ("upload-only", "folder"):
                self._send(403, b"denied\n")
                return
            if session["role"] == ROLE_ACCOUNTANT and row["folder"] != (session["folder"] or ""):
                store.audit("share_upload", "denied", role=session["role"], scope=row["scope"], share_id=row["share_id"], detail="folder")
                self._send(403, b"denied\n")
                return
            try:
                name = normalize_relpath(form.get("name", ""), field="name")
            except TaxShareError:
                self._send(400, b"name required\n")
                return
            body = raw
            if len(body) > MAX_UPLOAD_BYTES:
                self._send(413, b"too large\n")
                return
            inbox = config.inbox_dir / row["share_id"] / row["folder"]
            inbox.mkdir(parents=True, exist_ok=True)
            target = inbox / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(body)
            store.audit("share_upload", "allowed", role=session["role"], scope=row["scope"], share_id=row["share_id"])
            self._send(201, b"uploaded\n")

        def _revoke(self, session, form: dict[str, str], peer: str) -> None:
            if session["role"] != ROLE_OWNER:
                store.audit("share_revoke", "denied", role=session["role"], detail="role")
                self._send(403, b"denied\n")
                return
            if not store.rate_limit(f"revoke:{session['subject'] or peer}"):
                self._send(429, b"too many attempts\n")
                return
            share_id = form.get("share_id", "")
            if not share_id or not store.revoke_share(share_id, owner=session["subject"] or ""):
                self._send(403, b"denied\n")
                return
            self._send(200, b"revoked\n")

        def _create(self, session, form: dict[str, str]) -> None:
            if session["role"] != ROLE_OWNER:
                store.audit("share_create", "denied", role=session["role"], detail="role")
                self._send(403, b"denied\n")
                return
            try:
                share_id, selector = store.create_share(
                    owner=session["subject"] or "",
                    scope=form.get("scope", "folder"),
                    folder=form.get("folder", ""),
                    document=form.get("document", ""),
                    code=form.get("code") or None,
                    ttl_seconds=int(form.get("ttl", "3600")),
                    max_uses=int(form.get("max_uses", "1")),
                    one_time=form.get("one_time", "") in ("1", "true", "on"),
                )
            except (TaxShareError, ValueError):
                store.audit("share_create", "denied", role=session["role"], detail="invalid")
                self._send(400, b"invalid\n")
                return
            host = secret.business_host()
            if not host:
                store.audit("share_create", "denied", role=session["role"], detail="domain")
                self._send(503, b"business host unavailable\n")
                return
            url = f"{config.scheme}://{host}/share/exchange/{selector}"
            self._send(201, json.dumps({"share_id": share_id, "exchange_url": url}).encode())

    return Handler


def make_server(store: ShareStore, config: ShareConfig, secret: SecretStore, host: str, port: int, jwks: JwksCache | None = None, token_fetch=None) -> ThreadingHTTPServer:
    handler = build_handler(store, config, secret, jwks, token_fetch)
    return ThreadingHTTPServer((host, port), handler)


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------
def _default_options() -> ShareConfig:
    state_dir = Path(os.environ.get("TAX_SHARE_STATE_DIR", "/persist/srv/tax-share"))
    return ShareConfig(
        db_path=Path(os.environ.get("TAX_SHARE_DB", str(state_dir / "share.db"))),
        secret_file=Path(os.environ.get("TAX_SHARE_SECRET_FILE", "/run/secrets/tax-portal-share.json")),
        domain_file=Path(os.environ.get("TAX_SHARE_DOMAIN_FILE", "/run/secrets/context-domains.json")),
        authority_file=Path(os.environ.get("TAX_SHARE_AUTHORITY_FILE", "/run/secrets/context-authority.json")),
        docs_dir=Path(os.environ.get("TAX_SHARE_DOCS_DIR", str(state_dir / "documents"))),
        inbox_dir=Path(os.environ.get("TAX_SHARE_INBOX_DIR", str(state_dir / "inbox"))),
        audit_file=Path(os.environ.get("TAX_SHARE_AUDIT_FILE", str(state_dir / "audit.jsonl"))),
        scheme=os.environ.get("TAX_SHARE_SCHEME", "https"),
        host=os.environ.get("TAX_SHARE_HOST", "127.0.0.1"),
        port=int(os.environ.get("TAX_SHARE_PORT", "8092")),
    )


def exchange_url(config: ShareConfig, secret: SecretStore, selector: str) -> str:
    host = secret.business_host()
    if not host:
        raise TaxShareError("business service host is not materialized from SOPS")
    return f"{config.scheme}://{host}/share/exchange/{selector}"


def cmd_create(args: argparse.Namespace, config: ShareConfig, secret: SecretStore, store: ShareStore) -> int:
    code = args.code
    if code is None:
        candidates = secret.code_candidates()
        code = candidates[0] if candidates else None
    share_id, selector = store.create_share(
        owner=args.owner,
        scope=args.scope,
        folder=args.folder,
        document=args.document or "",
        code=code,
        ttl_seconds=args.ttl,
        max_uses=args.max_uses,
        one_time=args.one_time,
    )
    url = exchange_url(config, secret, selector)
    print(f"share_id={share_id}")
    print(f"exchange_url={url}")
    print("psk=from SOPS tax-portal-share/psk (never printed)")
    return 0


def cmd_list(args: argparse.Namespace, store: ShareStore) -> int:
    for row in store.list_shares(args.owner):
        print(
            f"{row['share_id']} scope={row['scope']} folder={row['folder']} document={row['document']} "
            f"uses={row['uses']}/{row['max_uses']} one_time={bool(row['one_time'])} expires_at={row['expires_at']}"
        )
    return 0


def cmd_revoke(args: argparse.Namespace, store: ShareStore) -> int:
    ok = store.revoke_share(args.share_id, owner=args.owner)
    print("revoked" if ok else "not found")
    return 0 if ok else 1


def cmd_serve(config: ShareConfig, secret: SecretStore, store: ShareStore) -> int:
    server = make_server(store, config, secret, config.host, config.port)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


def _fixture_secret(doc: dict) -> dict:
    return {
        "tax-portal-share/psk": doc["psk"],
        "tax-portal-share/previous_psk": doc.get("previous_psk", ""),
        "tax-portal-share/code": doc.get("code", ""),
        "tax-portal-share/oidc_business_client_id": "business-client",
        "tax-portal-share/oidc_business_client_secret": "business-secret",
        "tax-portal-share/oidc_business_groups": "tax-portal-owner,tax-portal-accountant",
        "tax-portal-share/oidc_accountant_client_id": "accountant-client",
        "tax-portal-share/oidc_accountant_client_secret": "accountant-secret",
        "tax-portal-share/oidc_accountant_groups": "tax-portal-accountant",
    }


def selftest() -> int:
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        docs = root / "documents"
        (docs / "2025/tax").mkdir(parents=True)
        (docs / "2025/tax/letter.pdf").write_bytes(b"%PDF-1.4 secret tax letter")
        domains = root / "domains.json"
        domains.write_text(json.dumps({"business": "business.example.test", "private": "private.example.test"}))
        authority = root / "authority.json"
        authority.write_text(json.dumps({"authority": "base.example.test"}))
        secret_file = root / "secret.json"
        fixture = {"psk": "active-psk-value", "previous_psk": "prev-psk-value", "code": "code-1"}
        secret_file.write_text(json.dumps(_fixture_secret(fixture)))
        config = ShareConfig(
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
        secret = SecretStore(config)
        assert secret.business_host() == "tax-portal.business.example.test"
        assert secret.authority() == "base.example.test"
        assert secret.issuer() == "https://auth.base.example.test/application/o/tax-portal-business/"
        assert secret.psk_candidates() == ["active-psk-value", "prev-psk-value"]
        store = ShareStore(config)
        try:
            share_id, selector = store.create_share(
                owner="operator",
                scope="folder",
                folder="2025/tax",
                document="letter.pdf",
                code=None,
                ttl_seconds=3600,
                max_uses=2,
                one_time=False,
            )
            assert share_id and selector
            assert "business.example.test" in exchange_url(config, secret, selector)
            assert "base.example.test" not in exchange_url(config, secret, selector)
            assert store.exchange(selector, "wrong", "", secret) is None
            res = store.exchange(selector, "active-psk-value", "", secret)
            assert res is not None and res["share_id"] == share_id
            audit = config.audit_file.read_text()
            for value in ("active-psk-value", "prev-psk-value", "letter.pdf"):
                assert value not in audit
            assert "share_exchange" in audit and "allowed" in audit and "denied" in audit
            # rotation: previous generation accepted during grace, new active accepted
            fixture2 = {"psk": "new-psk-value", "previous_psk": "active-psk-value", "code": "code-1"}
            secret_file.write_text(json.dumps(_fixture_secret(fixture2)))
            os.utime(secret_file, ns=(time.time_ns() + 1_000_000, time.time_ns() + 1_000_000))
            secret2 = SecretStore(config)
            assert secret2.psk_candidates() == ["new-psk-value", "active-psk-value"]
            # one-time share: second exchange denied
            ot_id, ot_sel = store.create_share(
                owner="operator", scope="folder", folder="2025/tax", document="letter.pdf",
                code=None, ttl_seconds=3600, max_uses=1, one_time=True,
            )
            assert store.exchange(ot_sel, "new-psk-value", "", secret2) is not None
            assert store.exchange(ot_sel, "new-psk-value", "", secret2) is None
            # expired share denied
            exp_id, exp_sel = store.create_share(
                owner="operator", scope="folder", folder="2025/tax", document="letter.pdf",
                code=None, ttl_seconds=-1, max_uses=1, one_time=False,
            )
            assert store.exchange(exp_sel, "new-psk-value", "", secret2) is None
            # wrong code denied when the share carries a code
            cd_id, cd_sel = store.create_share(
                owner="operator", scope="folder", folder="2025/tax", document="letter.pdf",
                code="code-1", ttl_seconds=3600, max_uses=1, one_time=False,
            )
            assert store.exchange(cd_sel, "new-psk-value", "wrong", secret2) is None
            assert store.exchange(cd_sel, "new-psk-value", "code-1", secret2) is not None
            # upload-only share accepts upload scope
            up_id, up_sel = store.create_share(
                owner="operator", scope="upload-only", folder="2025/tax", document="",
                code=None, ttl_seconds=3600, max_uses=1, one_time=False,
            )
            up = store.exchange(up_sel, "new-psk-value", "", secret2)
            assert up is not None and up["scope"] == "upload-only"
            # missing business domain fails closed
            domains.write_text(json.dumps({"private": "private.example.test"}))
            secret3 = SecretStore(config)
            assert secret3.business_host() == ""
            try:
                exchange_url(config, secret3, selector)
                raise AssertionError("missing business domain did not fail closed")
            except TaxShareError:
                pass
        finally:
            store.close()
    print("tax-share: selftest PASS")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="tax-share")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("serve", help="run the share HTTP service")

    create = sub.add_parser("create", help="create a scoped share link")
    create.add_argument("--owner", required=True)
    create.add_argument("--scope", required=True, choices=sorted(SCOPES))
    create.add_argument("--folder", required=True)
    create.add_argument("--document", default="")
    create.add_argument("--code", default=None)
    create.add_argument("--ttl", type=int, default=3600)
    create.add_argument("--max-uses", type=int, default=1)
    create.add_argument("--one-time", action="store_true")

    listing = sub.add_parser("list", help="list active shares for an owner")
    listing.add_argument("--owner", required=True)

    revoke = sub.add_parser("revoke", help="revoke a share")
    revoke.add_argument("--owner", required=True)
    revoke.add_argument("--share-id", required=True)
    return parser


def main(argv: list[str]) -> int:
    if argv == ["--selftest"]:
        return selftest()
    parser = build_parser()
    args = parser.parse_args(argv)
    config = _default_options()
    secret = SecretStore(config)
    store = ShareStore(config)
    try:
        if args.command == "serve":
            return cmd_serve(config, secret, store)
        if args.command == "create":
            return cmd_create(args, config, secret, store)
        if args.command == "list":
            return cmd_list(args, store)
        if args.command == "revoke":
            return cmd_revoke(args, store)
    except TaxShareError as error:
        print(f"tax-share: {error}", file=sys.stderr)
        return 1
    finally:
        store.close()
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
