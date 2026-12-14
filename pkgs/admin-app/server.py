#!/usr/bin/env python3
"""Admin and client surfaces of the autonomous pentesting service.

One process serves both surfaces; the Host header decides which one:

    admin.<domain>          the operator's area
    <32-hex-id>.<domain>    one client's own area
    anything else           404

Authentication is delegated to Authentik over OpenID Connect. The application
stores no password, TOTP seed, or session-signing secret of its own: it
exchanges the authorization code with PKCE, verifies the signed ID token, and
requires the Authentik flow to have proven both a password and a second factor.
Operator authority is the Authentik superuser group; client authority is the
Authentik username matching the host's client id plus the clients group.

Surfaces never share authority. A session is stored with the surface and the
subject it was created for, and a request is only authenticated when all three
match: a client cookie replayed at the admin host, or a cookie for one client
id replayed at another, is not a session for anything.

Standard library only, SQLite for state, one listening port.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import html
import json
import os
import re
import secrets
import sqlite3
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8080"))
DATA_DIR = os.environ.get("DATA_DIR", "/data")
DB_PATH = os.path.join(DATA_DIR, "admin-app.sqlite3")

WEB_DOMAINS = [
    d.strip().lower()
    for d in os.environ.get("WEB_DOMAINS", "").replace(",", " ").split()
    if d.strip()
]

OIDC_ISSUER = os.environ.get("OIDC_ISSUER", "").strip()
OIDC_CLIENT_ID = os.environ.get("OIDC_CLIENT_ID", "").strip()
OIDC_CLIENT_SECRET = os.environ.get("OIDC_CLIENT_SECRET", "").strip()
OIDC_ADMIN_GROUP = os.environ.get("OIDC_ADMIN_GROUP", "authentik Admins")
OIDC_CLIENT_GROUP = os.environ.get("AUTHENTIK_CLIENTS_GROUP", "autopersist-clients")

AUTHENTIK_API_URL = os.environ.get("AUTHENTIK_API_URL", "").rstrip("/")
AUTHENTIK_API_TOKEN = os.environ.get("AUTHENTIK_API_TOKEN", "")

CLIENT_ID_RE = re.compile(r"^[0-9a-f]{32}$")
SESSION_TTL_SECONDS = 8 * 3600
SESSION_IDLE_SECONDS = 30 * 60
OIDC_FLOW_TTL_SECONDS = 10 * 60
OIDC_COOKIE = "oidc_flow"


class AuthError(Exception):
    """An identity assertion was not acceptable."""


class UpstreamError(Exception):
    """An identity-provider request failed."""

    def __init__(self, status: int, detail: str = "") -> None:
        super().__init__(f"upstream status {status}")
        self.status = status
        self.detail = detail


# --- state ------------------------------------------------------------------

def connect() -> sqlite3.Connection:
    os.makedirs(DATA_DIR, exist_ok=True)
    db = sqlite3.connect(DB_PATH, timeout=10)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA journal_mode=WAL")
    return db


def init_db() -> None:
    with connect() as db:
        existing = db.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='clients'"
        ).fetchone()
        if existing:
            cols = {row["name"] for row in db.execute("PRAGMA table_info(clients)")}
            if "password_hash" in cols:
                # The local-password mechanism is gone. Drop its material and
                # invalidate every session it could have authenticated.
                db.execute("ALTER TABLE clients DROP COLUMN password_hash")
                sessions_exist = db.execute(
                    "SELECT 1 FROM sqlite_master WHERE type='table' AND name='sessions'"
                ).fetchone()
                if sessions_exist:
                    db.execute("DELETE FROM sessions")
            if "authentik_pk" not in cols:
                db.execute("ALTER TABLE clients ADD COLUMN authentik_pk INTEGER")

        db.executescript(
            """
            CREATE TABLE IF NOT EXISTS clients (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              status TEXT NOT NULL DEFAULT 'active',
              created_at INTEGER NOT NULL,
              runtime_state TEXT NOT NULL DEFAULT 'stopped',
              data_state TEXT NOT NULL DEFAULT 'locked',
              app_health TEXT NOT NULL DEFAULT 'unknown',
              rep_last_attempt INTEGER,
              rep_last_success INTEGER,
              rep_outcome TEXT NOT NULL DEFAULT 'never',
              guest_version TEXT NOT NULL DEFAULT 'unassigned',
              app_version TEXT NOT NULL DEFAULT 'unassigned',
              authentik_pk INTEGER
            );
            CREATE TABLE IF NOT EXISTS sessions (
              token TEXT PRIMARY KEY,
              surface TEXT NOT NULL,
              subject TEXT NOT NULL,
              csrf TEXT NOT NULL,
              id_token TEXT NOT NULL DEFAULT '',
              created_at INTEGER NOT NULL,
              last_seen_at INTEGER NOT NULL,
              expires_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS oidc_flows (
              state TEXT PRIMARY KEY,
              surface TEXT NOT NULL,
              subject TEXT NOT NULL,
              host TEXT NOT NULL,
              nonce TEXT NOT NULL,
              verifier TEXT NOT NULL,
              expires_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS audit (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              at INTEGER NOT NULL,
              actor TEXT NOT NULL,
              action TEXT NOT NULL,
              target TEXT NOT NULL,
              outcome TEXT NOT NULL
            );
            """
        )

        # Sessions created before OIDC lack the CSRF/id-token columns and were
        # authenticated by the retired mechanism; never keep them alive across
        # the migration.
        scols = {row["name"] for row in db.execute("PRAGMA table_info(sessions)")}
        invalidate = False
        if "csrf" not in scols:
            db.execute("ALTER TABLE sessions ADD COLUMN csrf TEXT NOT NULL DEFAULT ''")
            invalidate = True
        if "id_token" not in scols:
            db.execute("ALTER TABLE sessions ADD COLUMN id_token TEXT NOT NULL DEFAULT ''")
        if "last_seen_at" not in scols:
            db.execute("ALTER TABLE sessions ADD COLUMN last_seen_at INTEGER NOT NULL DEFAULT 0")
            invalidate = True
        if invalidate:
            db.execute("DELETE FROM sessions")
        db.commit()


def audit(db: sqlite3.Connection, actor: str, action: str, target: str,
          outcome: str) -> None:
    db.execute(
        "INSERT INTO audit (at, actor, action, target, outcome) VALUES (?,?,?,?,?)",
        (int(time.time()), actor, action, target, outcome),
    )


# --- upstream requests ------------------------------------------------------

def http_json(method: str, url: str, payload: dict | None = None,
              headers: dict[str, str] | None = None,
              form: bool = False, timeout: int = 10):
    hdrs = {
        "Accept": "application/json",
        "User-Agent": "admin-app",
    }
    hdrs.update(headers or {})
    body = None
    if payload is not None:
        if form:
            body = urllib.parse.urlencode(payload).encode("utf-8")
            hdrs["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            body = json.dumps(payload).encode("utf-8")
            hdrs["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data=body, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            status = response.status
            raw = response.read()
    except urllib.error.HTTPError as exc:
        raw = exc.read()
        raise UpstreamError(exc.code, raw[:512].decode("utf-8", "replace")) from None
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise UpstreamError(0, str(exc)) from None
    if not raw:
        return None
    try:
        return json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        raise UpstreamError(status, "non-json response") from None


_discovery: dict | None = None
_discovery_expires = 0.0
_discovery_lock = threading.Lock()


def oidc_discovery() -> dict:
    global _discovery, _discovery_expires
    if not (OIDC_ISSUER and OIDC_CLIENT_ID and OIDC_CLIENT_SECRET):
        raise UpstreamError(0, "oidc not configured")
    now = time.time()
    with _discovery_lock:
        if _discovery is not None and now < _discovery_expires:
            return _discovery
        base = OIDC_ISSUER if OIDC_ISSUER.endswith("/") else OIDC_ISSUER + "/"
        doc = http_json("GET", base + ".well-known/openid-configuration")
        if not isinstance(doc, dict):
            raise UpstreamError(0, "invalid discovery document")
        if doc.get("issuer") != OIDC_ISSUER:
            raise UpstreamError(0, "issuer mismatch in discovery document")
        for field in ("authorization_endpoint", "token_endpoint", "end_session_endpoint"):
            if not isinstance(doc.get(field), str) or not doc[field].startswith("https://"):
                raise UpstreamError(0, f"discovery missing {field}")
        _discovery = doc
        _discovery_expires = now + 3600
        return doc


def authentik_api(method: str, path: str, payload: dict | None = None):
    if not (AUTHENTIK_API_URL and AUTHENTIK_API_TOKEN):
        raise UpstreamError(0, "authentik api not configured")
    return http_json(
        method,
        AUTHENTIK_API_URL + path,
        payload=payload,
        headers={"Authorization": f"Bearer {AUTHENTIK_API_TOKEN}"},
    )


def api_results(data) -> list[dict]:
    if isinstance(data, dict):
        results = data.get("results")
        if isinstance(results, list):
            return [item for item in results if isinstance(item, dict)]
    if isinstance(data, list):
        return [item for item in data if isinstance(item, dict)]
    return []


def clients_group_pk() -> str:
    query = urllib.parse.urlencode({"name": OIDC_CLIENT_GROUP})
    results = api_results(authentik_api("GET", f"/core/groups/?{query}"))
    if len(results) != 1:
        raise UpstreamError(0, "clients group not found")
    pk = results[0].get("pk")
    if not isinstance(pk, str) or not pk:
        raise UpstreamError(0, "clients group has no pk")
    return pk


def authentik_user_pk(client_id: str, known_pk: int | None = None) -> int | None:
    if known_pk is not None:
        return known_pk
    query = urllib.parse.urlencode({"username": client_id})
    results = api_results(authentik_api("GET", f"/core/users/?{query}"))
    for item in results:
        if item.get("username") == client_id and isinstance(item.get("pk"), int):
            return item["pk"]
    return None


def authentik_revoke_sessions(client_id: str) -> None:
    query = urllib.parse.urlencode({"user__username": client_id})
    sessions = api_results(authentik_api("GET", f"/core/authenticated_sessions/?{query}"))
    for session in sessions:
        uuid = session.get("uuid")
        if not isinstance(uuid, str) or not uuid:
            continue
        try:
            authentik_api("DELETE", f"/core/authenticated_sessions/{uuid}/")
        except UpstreamError as exc:
            if exc.status != 404:
                raise


def authentik_create_user(client_id: str, name: str, password: str) -> int:
    group_pk = clients_group_pk()
    created = authentik_api(
        "POST",
        "/core/users/",
        {
            "username": client_id,
            "name": name,
            "email": "",
            "is_active": True,
            "type": "internal",
            "path": "users",
            "groups": [group_pk],
        },
    )
    if not isinstance(created, dict) or not isinstance(created.get("pk"), int):
        raise UpstreamError(0, "user creation returned no pk")
    pk = created["pk"]
    try:
        authentik_api("POST", f"/core/users/{pk}/set_password/", {"password": password})
    except UpstreamError:
        try:
            authentik_api("DELETE", f"/core/users/{pk}/")
        except UpstreamError:
            pass
        raise
    return pk


def authentik_delete_user(client_id: str, known_pk: int | None = None) -> None:
    pk = authentik_user_pk(client_id, known_pk)
    if pk is None:
        return
    authentik_revoke_sessions(client_id)
    try:
        authentik_api("DELETE", f"/core/users/{pk}/")
    except UpstreamError as exc:
        if exc.status != 404:
            raise


def authentik_set_active(client_id: str, active: bool,
                         known_pk: int | None = None) -> None:
    pk = authentik_user_pk(client_id, known_pk)
    if pk is None:
        raise UpstreamError(404, "user not found")
    authentik_api("PATCH", f"/core/users/{pk}/", {"is_active": active})
    if not active:
        authentik_revoke_sessions(client_id)


# --- OIDC token verification ------------------------------------------------

def b64url_decode(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def verify_id_token(id_token: str, nonce: str) -> dict:
    if not isinstance(id_token, str) or id_token.count(".") != 2:
        raise AuthError("malformed id_token")
    header_b64, payload_b64, signature_b64 = id_token.split(".")
    try:
        header = json.loads(b64url_decode(header_b64))
        claims = json.loads(b64url_decode(payload_b64))
        signature = b64url_decode(signature_b64)
    except (ValueError, TypeError):
        raise AuthError("undecodable id_token") from None
    if not isinstance(header, dict) or header.get("alg") != "HS256":
        raise AuthError("unexpected signing algorithm")
    signing_input = f"{header_b64}.{payload_b64}".encode("ascii")
    expected = hmac.new(
        OIDC_CLIENT_SECRET.encode("utf-8"), signing_input, hashlib.sha256
    ).digest()
    if not hmac.compare_digest(expected, signature):
        raise AuthError("bad id_token signature")
    if not isinstance(claims, dict):
        raise AuthError("malformed id_token claims")
    if claims.get("iss") != OIDC_ISSUER:
        raise AuthError("issuer mismatch")
    audience = claims.get("aud")
    if isinstance(audience, list):
        if OIDC_CLIENT_ID not in audience:
            raise AuthError("audience mismatch")
    elif audience != OIDC_CLIENT_ID:
        raise AuthError("audience mismatch")
    now = time.time()
    exp = claims.get("exp")
    if not isinstance(exp, (int, float)) or exp < now - 30:
        raise AuthError("id_token expired")
    iat = claims.get("iat")
    if isinstance(iat, (int, float)) and iat > now + 120:
        raise AuthError("id_token issued in the future")
    token_nonce = claims.get("nonce")
    if not isinstance(token_nonce, str) or not hmac.compare_digest(token_nonce, nonce):
        raise AuthError("nonce mismatch")
    if not isinstance(claims.get("sub"), str) or not claims["sub"]:
        raise AuthError("missing subject")
    amr = claims.get("amr")
    if not isinstance(amr, list) or "pwd" not in amr or "mfa" not in amr:
        raise AuthError("password and second factor were not both proven")
    return claims


# --- host -> surface --------------------------------------------------------

def surface_for_host(host_header: str) -> tuple[str, str | None] | None:
    """Resolve the Host header to (surface, subject).

    The domains come from deployment data (WEB_DOMAINS), so a host outside them
    is not ours and answers 404.
    """
    host = (host_header or "").split(",")[0].strip().lower()
    if host.startswith("["):
        host = host.rsplit("]", 1)[0] + "]"
    else:
        host = host.split(":")[0]
    host = host.rstrip(".")
    for domain in WEB_DOMAINS:
        if not host.endswith("." + domain):
            continue
        label = host[: -(len(domain) + 1)]
        if "." in label or not label:
            return None
        if label == "admin":
            return ("admin", None)
        if CLIENT_ID_RE.match(label):
            return ("client", label)
        return None
    return None


def host_only(host_header: str) -> str:
    host = (host_header or "").split(",")[0].strip().lower()
    if host.startswith("["):
        return host.rsplit("]", 1)[0] + "]"
    return host.split(":")[0].rstrip(".")


# --- presentation -----------------------------------------------------------

PAGE = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{title}</title>
<style>
 body{{font-family:system-ui,sans-serif;max-width:52rem;margin:2rem auto;padding:0 1rem;line-height:1.5}}
 table{{border-collapse:collapse;width:100%}}
 th,td{{text-align:left;padding:.4rem .6rem;border-bottom:1px solid #ddd}}
 code{{background:#f4f4f4;padding:.1rem .3rem}}
 .err{{color:#a00}} .muted{{color:#666}} form{{margin:1rem 0}}
 input,button{{padding:.4rem .6rem;font-size:1rem}}
</style></head><body>
<h1>{heading}</h1>
{body}
</body></html>
"""


def page(heading: str, body: str) -> bytes:
    return PAGE.format(title=heading, heading=heading, body=body).encode()


def esc(value: object) -> str:
    return html.escape("" if value is None else str(value), quote=True)


def csrf_input(session: sqlite3.Row) -> str:
    return f'<input type="hidden" name="_csrf" value="{esc(session["csrf"])}">'


# --- request handling -------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "admin-app"

    def log_message(self, fmt: str, *args: object) -> None:  # noqa: D401
        # Never log query strings: OIDC callbacks carry single-use codes and
        # state. Only method and path are operationally useful here.
        path = urllib.parse.urlsplit(getattr(self, "path", "")).path
        print(f"{self.address_string()} {getattr(self, 'command', '-')} {path}", flush=True)

    # -- helpers ----------------------------------------------------------

    def _send(self, status: int, body: bytes, content_type: str = "text/html; charset=utf-8",
              headers: list[tuple[str, str]] | None = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Strict-Transport-Security", "max-age=31536000; includeSubDomains")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; "
            "frame-ancestors 'none'; base-uri 'none'",
        )
        for key, value in (headers or []):
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _redirect(self, location: str, extra: list[tuple[str, str]] | None = None) -> None:
        headers = [("Location", location)]
        headers.extend(extra or [])
        self._send(303, b"", headers=headers)

    def _form(self) -> dict[str, str]:
        length = int(self.headers.get("Content-Length") or 0)
        if length < 0 or length > 65536:
            return {}
        raw = self.rfile.read(length).decode("utf-8", "replace") if length else ""
        parsed = urllib.parse.parse_qs(raw, keep_blank_values=True)
        return {k: v[0] for k, v in parsed.items()}

    def _cookie(self, name: str) -> str | None:
        jar = cookies.SimpleCookie(self.headers.get("Cookie", ""))
        morsel = jar.get(name)
        return morsel.value if morsel else None

    def _session(self, db: sqlite3.Connection, surface: str,
                 subject: str | None) -> sqlite3.Row | None:
        token = self._cookie("sid")
        if not token:
            return None
        row = db.execute(
            "SELECT * FROM sessions WHERE token=?",
            (token,),
        ).fetchone()
        now = int(time.time())
        if row is None:
            return None
        if row["expires_at"] < now or now - row["last_seen_at"] > SESSION_IDLE_SECONDS:
            db.execute("DELETE FROM sessions WHERE token=?", (token,))
            db.commit()
            return None
        # The cookie is only a session for the surface and subject it was made
        # for; replaying it anywhere else authenticates nothing.
        if row["surface"] != surface or row["subject"] != (subject or "admin"):
            return None
        db.execute("UPDATE sessions SET last_seen_at=? WHERE token=?", (now, token))
        db.commit()
        return row

    def _login(self, db: sqlite3.Connection, surface: str, subject: str,
               actor: str, id_token: str) -> None:
        token = secrets.token_urlsafe(32)
        csrf = secrets.token_urlsafe(32)
        now = int(time.time())
        db.execute(
            "INSERT INTO sessions"
            " (token, surface, subject, csrf, id_token, created_at, last_seen_at, expires_at)"
            " VALUES (?,?,?,?,?,?,?,?)",
            (token, surface, subject, csrf, id_token, now, now,
             now + SESSION_TTL_SECONDS),
        )
        audit(db, actor, "login", surface, "ok")
        db.commit()
        cookie = (
            f"sid={token}; Path=/; HttpOnly; Secure; SameSite=Lax; "
            f"Max-Age={SESSION_TTL_SECONDS}"
        )
        self._redirect("/", extra=[("Set-Cookie", cookie)])

    def _clear_cookie(self, name: str) -> tuple[str, str]:
        return (
            "Set-Cookie",
            f"{name}=; Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=0",
        )

    def _check_csrf(self, session: sqlite3.Row, form: dict[str, str]) -> bool:
        supplied = form.get("_csrf", "")
        return bool(supplied) and hmac.compare_digest(supplied, session["csrf"])

    def _service_unavailable(self, message: str) -> None:
        self._send(503, page("Authentication unavailable", f"<p class=err>{esc(message)}</p>"))

    def _auth_failure(self, message: str, extra: list[tuple[str, str]] | None = None) -> None:
        body = (
            f"<p class=err>{esc(message)}</p>"
            '<p><a href="/oidc/start">Try signing in again</a></p>'
        )
        self._send(401, page("Sign in failed", body), headers=extra)

    # -- dispatch ---------------------------------------------------------

    def do_GET(self) -> None:
        self._handle("GET")

    def do_POST(self) -> None:
        self._handle("POST")

    def do_HEAD(self) -> None:
        self._handle("GET")

    def _handle(self, method: str) -> None:
        split = urllib.parse.urlsplit(self.path)
        path = split.path
        query = urllib.parse.parse_qs(split.query, keep_blank_values=True)

        # The kubelet probe dials the pod directly with a pod IP as Host.
        if path == "/healthz":
            self._send(200, b"ok\n", content_type="text/plain; charset=utf-8")
            return

        host = host_only(self.headers.get("Host", ""))
        surface = surface_for_host(self.headers.get("Host", ""))
        if surface is None:
            self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
            return
        kind, subject = surface

        with connect() as db:
            if kind == "client":
                row = db.execute(
                    "SELECT * FROM clients WHERE id=?", (subject,)
                ).fetchone()
                if row is None:
                    # An id nobody created is indistinguishable from a host that
                    # is not ours.
                    self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
                    return

            if path == "/oidc/start" and method == "GET":
                self._oidc_start(db, kind, subject or "admin", host)
                return
            if path == "/oidc/callback" and method == "GET":
                self._oidc_callback(db, kind, subject or "admin", host, query)
                return
            if path == "/logout" and method == "POST":
                self._handle_logout(db, kind, subject or "admin", host)
                return

            if kind == "admin":
                self._admin(db, method, path, host)
            else:
                self._client(db, method, path, subject, host)

    # -- OIDC flow --------------------------------------------------------

    def _oidc_start(self, db: sqlite3.Connection, surface: str, subject: str,
                    host: str) -> None:
        try:
            discovery = oidc_discovery()
        except UpstreamError:
            self._service_unavailable("The identity provider is not reachable.")
            return
        state = secrets.token_urlsafe(32)
        nonce = secrets.token_urlsafe(32)
        verifier = secrets.token_urlsafe(64)
        challenge = base64.urlsafe_b64encode(
            hashlib.sha256(verifier.encode("ascii")).digest()
        ).rstrip(b"=").decode("ascii")
        now = int(time.time())
        db.execute("DELETE FROM oidc_flows WHERE expires_at < ?", (now,))
        db.execute(
            "INSERT INTO oidc_flows (state, surface, subject, host, nonce, verifier, expires_at)"
            " VALUES (?,?,?,?,?,?,?)",
            (state, surface, subject, host, nonce, verifier,
             now + OIDC_FLOW_TTL_SECONDS),
        )
        db.commit()
        params = {
            "response_type": "code",
            "client_id": OIDC_CLIENT_ID,
            "redirect_uri": f"https://{host}/oidc/callback",
            "scope": "openid profile email",
            "state": state,
            "nonce": nonce,
            "code_challenge": challenge,
            "code_challenge_method": "S256",
        }
        endpoint = discovery["authorization_endpoint"]
        separator = "&" if "?" in endpoint else "?"
        location = endpoint + separator + urllib.parse.urlencode(params)
        flow_cookie = (
            f"{OIDC_COOKIE}={state}; Path=/; HttpOnly; Secure; SameSite=Lax; "
            f"Max-Age={OIDC_FLOW_TTL_SECONDS}"
        )
        self._redirect(location, extra=[("Set-Cookie", flow_cookie)])

    def _oidc_callback(self, db: sqlite3.Connection, surface: str, subject: str,
                       host: str, query: dict[str, list[str]]) -> None:
        clear_flow = [self._clear_cookie(OIDC_COOKIE)]
        state = (query.get("state") or [""])[0]
        code = (query.get("code") or [""])[0]
        error = (query.get("error") or [""])[0]
        cookie_state = self._cookie(OIDC_COOKIE) or ""
        if error or not state or not code or not hmac.compare_digest(state, cookie_state):
            self._auth_failure("Sign in was not completed.", clear_flow)
            return

        flow = db.execute("SELECT * FROM oidc_flows WHERE state=?", (state,)).fetchone()
        db.execute("DELETE FROM oidc_flows WHERE state=?", (state,))
        db.commit()
        now = int(time.time())
        if (
            flow is None
            or flow["expires_at"] < now
            or flow["surface"] != surface
            or flow["subject"] != subject
            or flow["host"] != host
        ):
            self._auth_failure("Sign in was not completed.", clear_flow)
            return

        try:
            discovery = oidc_discovery()
            basic = base64.b64encode(
                f"{OIDC_CLIENT_ID}:{OIDC_CLIENT_SECRET}".encode("utf-8")
            ).decode("ascii")
            token_data = http_json(
                "POST",
                discovery["token_endpoint"],
                {
                    "grant_type": "authorization_code",
                    "code": code,
                    "redirect_uri": f"https://{host}/oidc/callback",
                    "code_verifier": flow["verifier"],
                },
                headers={"Authorization": f"Basic {basic}"},
                form=True,
            )
            if not isinstance(token_data, dict) or not token_data.get("id_token"):
                raise AuthError("token response missing id_token")
            id_token = token_data["id_token"]
            claims = verify_id_token(id_token, flow["nonce"])
        except (UpstreamError, AuthError):
            audit(db, "unknown", "login", surface, "denied")
            db.commit()
            self._auth_failure(
                "Your sign-in could not be verified. Try again.",
                clear_flow,
            )
            return

        username = claims.get("preferred_username")
        groups = claims.get("groups")
        if not isinstance(username, str) or not username or not isinstance(groups, list):
            audit(db, "unknown", "login", surface, "denied")
            db.commit()
            self._auth_failure("Your account is missing required claims.", clear_flow)
            return
        group_names = {str(group) for group in groups}

        if surface == "admin":
            if OIDC_ADMIN_GROUP not in group_names:
                audit(db, username, "login", "admin", "denied")
                db.commit()
                self._auth_failure("This account is not an operator account.", clear_flow)
                return
        else:
            row = db.execute(
                "SELECT status FROM clients WHERE id=?", (subject,)
            ).fetchone()
            if (
                row is None
                or row["status"] != "active"
                or username != subject
                or OIDC_CLIENT_GROUP not in group_names
            ):
                audit(db, username, "login", subject, "denied")
                db.commit()
                self._auth_failure("This account cannot access that client area.", clear_flow)
                return

        token = secrets.token_urlsafe(32)
        csrf = secrets.token_urlsafe(32)
        db.execute(
            "INSERT INTO sessions"
            " (token, surface, subject, csrf, id_token, created_at, last_seen_at, expires_at)"
            " VALUES (?,?,?,?,?,?,?,?)",
            (token, surface, subject, csrf, id_token, now, now,
             now + SESSION_TTL_SECONDS),
        )
        audit(db, username, "login", surface, "ok")
        db.commit()
        session_cookie = (
            f"sid={token}; Path=/; HttpOnly; Secure; SameSite=Lax; "
            f"Max-Age={SESSION_TTL_SECONDS}"
        )
        self._redirect(
            "/",
            extra=[
                self._clear_cookie(OIDC_COOKIE),
                ("Set-Cookie", session_cookie),
            ],
        )

    def _handle_logout(self, db: sqlite3.Connection, surface: str, subject: str,
                       host: str) -> None:
        session = self._session(db, surface, subject)
        if session is None:
            self._redirect("/", extra=[self._clear_cookie("sid")])
            return
        form = self._form()
        if not self._check_csrf(session, form):
            self._send(403, page("Forbidden", "<p class=err>Invalid request token.</p>"))
            return
        id_token = session["id_token"]
        actor = subject if surface == "client" else "admin"
        db.execute("DELETE FROM sessions WHERE token=?", (session["token"],))
        audit(db, actor, "logout", surface, "ok")
        db.commit()

        location = "/"
        try:
            discovery = oidc_discovery()
            params = {"post_logout_redirect_uri": f"https://{host}/"}
            if id_token:
                params["id_token_hint"] = id_token
            endpoint = discovery["end_session_endpoint"]
            separator = "&" if "?" in endpoint else "?"
            location = endpoint + separator + urllib.parse.urlencode(params)
        except UpstreamError:
            pass
        self._redirect(
            location,
            extra=[self._clear_cookie("sid")],
        )

    # -- admin surface ----------------------------------------------------

    def _admin(self, db: sqlite3.Connection, method: str, path: str, host: str) -> None:
        session = self._session(db, "admin", None)

        if path == "/" and method == "GET":
            if session is None:
                self._oidc_start(db, "admin", "admin", host)
                return
            self._admin_dashboard(db, session)
            return
        if path == "/login" and method == "GET":
            if session is not None:
                self._redirect("/")
                return
            self._oidc_start(db, "admin", "admin", host)
            return
        if path == "/logout" and method == "POST":
            self._handle_logout(db, "admin", "admin", host)
            return

        if session is None:
            if method == "GET":
                self._oidc_start(db, "admin", "admin", host)
            else:
                self._send(401, page("Unauthorized", "<p class=err>Sign in required.</p>"))
            return

        if path == "/clients" and method == "POST":
            form = self._form()
            if not self._check_csrf(session, form):
                self._send(403, page("Forbidden", "<p class=err>Invalid request token.</p>"))
                return
            self._admin_create(db, session, form)
            return
        match = re.fullmatch(r"/clients/([0-9a-f]{32})(?:/(suspend|resume|delete))?", path)
        if match and method == "GET" and not match.group(2):
            self._admin_client(db, match.group(1))
            return
        if match and method == "POST" and match.group(2):
            form = self._form()
            if not self._check_csrf(session, form):
                self._send(403, page("Forbidden", "<p class=err>Invalid request token.</p>"))
                return
            self._admin_mutate(db, match.group(1), match.group(2))
            return
        self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")

    def _admin_dashboard(self, db: sqlite3.Connection, session: sqlite3.Row) -> None:
        rows = db.execute(
            "SELECT id, name, status, runtime_state, data_state, rep_outcome"
            " FROM clients ORDER BY created_at DESC"
        ).fetchall()
        table = ["<table><tr><th>Name</th><th>Client id</th><th>Status</th>"
                 "<th>Sandbox</th><th>Data</th><th>Replication</th></tr>"]
        for row in rows:
            table.append(
                "<tr><td>{}</td><td><code>{}</code></td><td>{}</td><td>{}</td>"
                "<td>{}</td><td>{}</td></tr>".format(
                    esc(row["name"]), esc(row["id"]), esc(row["status"]),
                    esc(row["runtime_state"]), esc(row["data_state"]),
                    esc(row["rep_outcome"])))
        table.append("</table>")
        if not rows:
            table.append("<p class=muted>No clients yet.</p>")
        body = "".join(table)
        body += (
            '<form method="post" action="/clients">'
            f'{csrf_input(session)}'
            '<label>New client name <input name="name" required></label> '
            '<button type="submit">Create client</button></form>'
            '<form method="post" action="/logout">'
            f'{csrf_input(session)}'
            '<button type="submit">Sign out</button></form>'
        )
        self._send(200, page("Operator area", body))

    def _admin_create(self, db: sqlite3.Connection, session: sqlite3.Row,
                      form: dict[str, str]) -> None:
        name = form.get("name", "").strip()[:80]
        if not name:
            self._redirect("/")
            return
        for _ in range(3):
            client_id = secrets.token_hex(16)
            exists = db.execute(
                "SELECT 1 FROM clients WHERE id=?", (client_id,)
            ).fetchone()
            if exists is None:
                break
        else:
            self._send(500, page("Client creation failed", "<p class=err>No free identifier.</p>"))
            return

        password = secrets.token_urlsafe(18)
        try:
            pk = authentik_create_user(client_id, name, password)
        except UpstreamError:
            audit(db, "admin", "client.create", client_id, "failed")
            db.commit()
            self._send(
                502,
                page(
                    "Client creation failed",
                    "<p class=err>The identity provider refused the new account; "
                    "no client was created.</p>"
                    '<p><a href="/">Back to the operator area</a></p>',
                ),
            )
            return

        try:
            db.execute(
                "INSERT INTO clients (id, name, authentik_pk, created_at)"
                " VALUES (?,?,?,?)",
                (client_id, name, pk, int(time.time())),
            )
            audit(db, "admin", "client.create", client_id, "ok")
            db.commit()
        except sqlite3.Error:
            db.rollback()
            try:
                authentik_delete_user(client_id, pk)
            except UpstreamError:
                pass
            audit(db, "admin", "client.create", client_id, "failed")
            db.commit()
            self._send(
                500,
                page(
                    "Client creation failed",
                    "<p class=err>The client record could not be stored.</p>"
                    '<p><a href="/">Back to the operator area</a></p>',
                ),
            )
            return

        body = (
            f"<p>Created <strong>{esc(name)}</strong>.</p>"
            f"<p>Client id: <code>{esc(client_id)}</code></p>"
            f"<p>Initial password (shown once): <code>{esc(password)}</code></p>"
            '<p class="muted">The client area is served at '
            f"<code>https://{esc(client_id)}.{esc(WEB_DOMAINS[0] if WEB_DOMAINS else '')}/</code></p>"
            '<p class="muted">Two-factor authentication is enrolled in Authentik on '
            "the client's first sign-in.</p>"
            '<p><a href="/">Back to the operator area</a></p>'
        )
        self._send(200, page("Client created", body))

    def _admin_client(self, db: sqlite3.Connection, client_id: str) -> None:
        session = self._session(db, "admin", None)
        assert session is not None
        row = db.execute("SELECT * FROM clients WHERE id=?", (client_id,)).fetchone()
        if row is None:
            self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
            return
        fields = [
            ("Name", row["name"]), ("Client id", row["id"]),
            ("Status", row["status"]), ("Runtime state", row["runtime_state"]),
            ("Data protection", row["data_state"]),
            ("Application health", row["app_health"]),
            ("Last replication attempt", row["rep_last_attempt"]),
            ("Last successful replication", row["rep_last_success"]),
            ("Replication outcome", row["rep_outcome"]),
            ("Guest version", row["guest_version"]),
            ("Application version", row["app_version"]),
        ]
        body = "".join(f"<tr><th>{esc(k)}</th><td>{esc(v)}</td></tr>" for k, v in fields)
        body = f"<table>{body}</table>"
        for action in ("suspend", "resume", "delete"):
            body += (
                f'<form method="post" action="/clients/{esc(client_id)}/{action}">'
                f'{csrf_input(session)}'
                f'<button type="submit">{action.capitalize()} client</button></form>'
            )
        body += '<p><a href="/">Back to the operator area</a></p>'
        self._send(200, page(f"Client {row['name']}", body))

    def _admin_mutate(self, db: sqlite3.Connection, client_id: str,
                      action: str) -> None:
        row = db.execute(
            "SELECT id, status, authentik_pk FROM clients WHERE id=?", (client_id,)
        ).fetchone()
        if row is None:
            self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
            return
        try:
            if action == "delete":
                authentik_delete_user(client_id, row["authentik_pk"])
                db.execute("DELETE FROM clients WHERE id=?", (client_id,))
                db.execute("DELETE FROM sessions WHERE subject=?", (client_id,))
            elif action == "suspend":
                authentik_set_active(client_id, False, row["authentik_pk"])
                db.execute(
                    "UPDATE clients SET status='suspended', runtime_state='stopped' WHERE id=?",
                    (client_id,),
                )
                db.execute("DELETE FROM sessions WHERE subject=?", (client_id,))
            elif action == "resume":
                authentik_set_active(client_id, True, row["authentik_pk"])
                db.execute("UPDATE clients SET status='active' WHERE id=?", (client_id,))
            else:
                self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
                return
        except UpstreamError:
            audit(db, "admin", f"client.{action}", client_id, "failed")
            db.commit()
            self._send(
                502,
                page(
                    "Client action failed",
                    "<p class=err>The identity provider did not complete the action; "
                    "the client record was left unchanged.</p>"
                    f'<p><a href="/clients/{esc(client_id)}">Back to the client</a></p>',
                ),
            )
            return
        audit(db, "admin", f"client.{action}", client_id, "ok")
        db.commit()
        self._redirect(f"/clients/{client_id}")

    # -- client surface ---------------------------------------------------

    def _client(self, db: sqlite3.Connection, method: str, path: str,
                client_id: str, host: str) -> None:
        row = db.execute("SELECT * FROM clients WHERE id=?", (client_id,)).fetchone()
        assert row is not None
        session = self._session(db, "client", client_id)

        if path in ("/", "/login") and method == "GET":
            if row["status"] != "active":
                if session is not None:
                    db.execute("DELETE FROM sessions WHERE token=?", (session["token"],))
                    db.commit()
                self._send(
                    403,
                    page(
                        "Client suspended",
                        "<p>This client is suspended. Contact the operator.</p>",
                    ),
                )
                return
            if path == "/login" and session is not None:
                self._redirect("/")
                return
            if path == "/" and session is not None:
                self._client_status(row, session)
                return
            self._oidc_start(db, "client", client_id, host)
            return
        if path == "/logout" and method == "POST":
            self._handle_logout(db, "client", client_id, host)
            return
        if path != "/":
            self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
            return

        if session is None:
            if method == "GET":
                self._oidc_start(db, "client", client_id, host)
            else:
                self._send(401, page("Unauthorized", "<p class=err>Sign in required.</p>"))
            return
        if row["status"] != "active":
            db.execute("DELETE FROM sessions WHERE token=?", (session["token"],))
            db.commit()
            self._send(
                403,
                page(
                    "Client suspended",
                    "<p>This client is suspended. Contact the operator.</p>",
                ),
            )
            return
        self._client_status(row, session)

    def _client_status(self, row: sqlite3.Row, session: sqlite3.Row) -> None:
        def ago(ts: int | None) -> str:
            if not ts:
                return "never"
            return f"{int(time.time() - ts)} s ago"

        fields = [
            ("Runtime state", row["runtime_state"]),
            ("Data protection", row["data_state"]),
            ("Application health", row["app_health"]),
            ("Last replication attempt", ago(row["rep_last_attempt"])),
            ("Last replication outcome", row["rep_outcome"]),
            ("Last successful replication", ago(row["rep_last_success"])),
            ("Guest version", row["guest_version"]),
            ("Application version", row["app_version"]),
        ]
        body = "".join(f"<tr><th>{esc(k)}</th><td>{esc(v)}</td></tr>" for k, v in fields)
        body = f"<table>{body}</table>"
        body += ("<p class=err>If you lose the disk passphrase, the service cannot "
                 "recover your data.</p>")
        body += (
            '<form method="post" action="/logout">'
            f'{csrf_input(session)}'
            '<button type="submit">Sign out</button></form>'
        )
        self._send(200, page(f"Client area — {row['name']}", body))


def main() -> int:
    init_db()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"admin-app listening on :{PORT} for {WEB_DOMAINS}", flush=True)
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
