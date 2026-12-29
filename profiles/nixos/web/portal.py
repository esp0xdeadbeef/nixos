#!/usr/bin/env python3
"""WiFi re-enrollment portal with scoped one-time invites and server-side sessions.

WiFi credentials and the portal domain are read at runtime from SOPS-derived
files; no PSK, SSID, domain or invite token is baked into the Nix store, repo,
logs, audit records or unauthenticated pages. Invite/session handling follows
the scoped bootstrap-link model in nixos/server/s-delta/contact-intake.md.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import html
import http.client
import json
import os
import re
import secrets
import shutil
import sqlite3
import sys
import tempfile
import threading
import time
from dataclasses import dataclass
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlsplit

DOMAIN_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$")
AUTHORIZED_ROLES = {"operator", "family", "parent"}
SESSION_TTL_SECONDS = 7 * 24 * 3600
DEFAULT_ALIASES = {
    "access-client": "cobalt-clients",
    "access-clients": "cobalt-clients",
    "access-clients-vpn": "cobalt-clients-vpn",
    "clients": "cobalt-clients",
    "clients-vpn": "cobalt-clients-vpn",
    "mgmt": "cobalt-mgmt",
    "unlock": "cobalt-unlock",
}
SCHEMA = """
CREATE TABLE IF NOT EXISTS portal_tokens (
  selector TEXT PRIMARY KEY,
  validator_hash TEXT NOT NULL,
  role TEXT NOT NULL,
  sites TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  used_at INTEGER
);
CREATE TABLE IF NOT EXISTS portal_sessions (
  session_hash TEXT PRIMARY KEY,
  role TEXT NOT NULL,
  sites TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS audit_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  timestamp INTEGER NOT NULL,
  event TEXT NOT NULL,
  outcome TEXT NOT NULL,
  role TEXT,
  sites TEXT,
  detail TEXT
);
"""


@dataclass
class PortalConfig:
    db_path: Path
    wifi_path: Path
    domain_file: Path
    scheme: str = "https"


def token_hash(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def validate_domain(domain: str) -> str:
    domain = domain.strip()
    if not domain or "." not in domain or not DOMAIN_RE.fullmatch(domain):
        raise RuntimeError("portal domain is missing or invalid")
    return domain


def portal_base_url(config: PortalConfig) -> str:
    domain = validate_domain(config.domain_file.read_text(encoding="utf-8"))
    return f"{config.scheme}://{domain}/portal"


def normalize_site(planes: object, aliases: object) -> dict:
    if not isinstance(planes, dict):
        raise RuntimeError("wifi site has no planes mapping")
    clean_planes: dict[str, dict[str, str]] = {}
    for name, entry in planes.items():
        if not isinstance(entry, dict):
            continue
        ssid = entry.get("ssid")
        psk = entry.get("psk")
        if (
            isinstance(name, str)
            and name != "seed"
            and isinstance(ssid, str)
            and ssid
            and isinstance(psk, str)
            and psk
        ):
            clean_planes[name] = {"ssid": ssid, "psk": psk}
    if not clean_planes:
        raise RuntimeError("wifi secret has no usable planes")
    resolved: dict[str, str] = {}
    for alias, target in DEFAULT_ALIASES.items():
        if target in clean_planes:
            resolved[alias] = target
    for name in clean_planes:
        resolved.setdefault(name, name)
    if isinstance(aliases, dict):
        for alias, target in aliases.items():
            if isinstance(alias, str) and isinstance(target, str) and target in clean_planes:
                resolved[alias] = target
    return {"planes": clean_planes, "aliases": resolved}


def load_wifi(path: Path) -> dict[str, dict]:
    raw = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise RuntimeError("wifi secret is not a JSON object")
    if isinstance(raw.get("sites"), dict):
        sites: dict[str, dict] = {}
        for site, value in raw["sites"].items():
            if not isinstance(site, str) or not isinstance(value, dict):
                continue
            sites[site] = normalize_site(
                value.get("planes", {}), value.get("aliases", {})
            )
        if not sites:
            raise RuntimeError("wifi secret has no usable sites")
        return sites
    generations = raw.get("generations")
    if not isinstance(generations, dict) or not isinstance(generations.get("SEED"), dict):
        raise RuntimeError("wifi secret has no generations.SEED generation")
    return {"cobalt": normalize_site(generations["SEED"], {})}


def parse_sites(value: str) -> list[str]:
    return [item for item in value.split(",") if item]


class PortalStore:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.path = path
        self.lock = threading.RLock()
        self.conn = sqlite3.connect(str(path), timeout=10, check_same_thread=False)
        self.conn.row_factory = sqlite3.Row
        self.conn.executescript(SCHEMA)

    def close(self) -> None:
        with self.lock:
            self.conn.close()

    def audit(
        self,
        event: str,
        outcome: str,
        *,
        role: str | None = None,
        sites: list[str] | None = None,
        detail: str | None = None,
    ) -> None:
        with self.lock:
            self.conn.execute(
                "INSERT INTO audit_events(timestamp, event, outcome, role, sites, detail) VALUES (?,?,?,?,?,?)",
                (
                    int(time.time()),
                    event,
                    outcome,
                    role,
                    ",".join(sites) if sites else None,
                    detail,
                ),
            )
            self.conn.commit()

    def create_invite(self, role: str, sites: list[str], ttl_seconds: int) -> tuple[str, str]:
        if not role or not sites:
            raise RuntimeError("invite requires a role and at least one site")
        selector = secrets.token_urlsafe(12)
        validator = secrets.token_urlsafe(32)
        expires_at = int(time.time()) + ttl_seconds
        with self.lock:
            self.conn.execute(
                "INSERT INTO portal_tokens(selector, validator_hash, role, sites, expires_at, used_at) VALUES (?,?,?,?,?,NULL)",
                (selector, token_hash(validator), role, ",".join(sites), expires_at),
            )
            self.conn.commit()
        self.audit("invite_created", "ok", role=role, sites=sites)
        return selector, validator

    def consume_invite(self, selector: str, validator: str) -> tuple[str, str, list[str]] | None:
        now = int(time.time())
        with self.lock:
            self.conn.execute("BEGIN IMMEDIATE")
            try:
                row = self.conn.execute(
                    "SELECT validator_hash, role, sites, expires_at, used_at FROM portal_tokens WHERE selector=?",
                    (selector,),
                ).fetchone()
                if (
                    row is None
                    or row["used_at"] is not None
                    or row["expires_at"] < now
                    or not hmac.compare_digest(row["validator_hash"], token_hash(validator))
                ):
                    self.conn.rollback()
                    return None
                session_token = secrets.token_urlsafe(32)
                expires_at = now + SESSION_TTL_SECONDS
                self.conn.execute(
                    "UPDATE portal_tokens SET used_at=? WHERE selector=? AND used_at IS NULL",
                    (now, selector),
                )
                self.conn.execute(
                    "INSERT INTO portal_sessions(session_hash, role, sites, expires_at) VALUES (?,?,?,?)",
                    (
                        token_hash(session_token),
                        row["role"],
                        row["sites"],
                        expires_at,
                    ),
                )
                self.conn.commit()
                return session_token, row["role"], parse_sites(row["sites"])
            except Exception:
                self.conn.rollback()
                raise

    def get_session(self, session_token: str) -> tuple[str, list[str]] | None:
        if not session_token:
            return None
        with self.lock:
            row = self.conn.execute(
                "SELECT role, sites, expires_at FROM portal_sessions WHERE session_hash=?",
                (token_hash(session_token),),
            ).fetchone()
        if row is None or row["expires_at"] < int(time.time()):
            return None
        return row["role"], parse_sites(row["sites"])


def render_portal_page(
    role: str,
    allowed_sites: list[str],
    sites: dict[str, dict],
    base_url: str,
) -> str:
    rows: list[str] = []
    for site_name in allowed_sites:
        site = sites.get(site_name)
        if not site:
            continue
        rows.append(f"<h2>{html.escape(site_name)}</h2>")
        rows.append(
            "<table><thead><tr><th>access-client / plane</th><th>SSID</th>"
            "<th>password</th></tr></thead><tbody>"
        )
        for alias in sorted(site["aliases"]):
            plane_name = site["aliases"][alias]
            plane = site["planes"][plane_name]
            rows.append(
                "<tr>"
                f"<td>{html.escape(alias)} ({html.escape(plane_name)})</td>"
                f"<td>{html.escape(plane['ssid'])}</td>"
                f"<td>{html.escape(plane['psk'])}</td>"
                "</tr>"
            )
        rows.append("</tbody></table>")
    if not rows:
        rows.append("<p>No sites are assigned to this access session.</p>")
    return (
        "<!doctype html><html><head><meta charset='utf-8'>"
        "<title>WiFi Enroll</title></head><body>"
        f"<h1>WiFi re-enrollment</h1><p>role: {html.escape(role)}</p>"
        + "".join(rows)
        + f"<p>Enrollment instructions: open <a href='{html.escape(base_url)}'>"
        f"{html.escape(base_url)}</a> on a device without a LAN cable, join the "
        "SSID for the required access-client/plane alias, and enter the password "
        "shown above.</p>"
        "</body></html>"
    )


def build_handler(store: PortalStore, config: PortalConfig):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            return

        def _send(
            self,
            status: int,
            body: str,
            *,
            content_type: str = "text/plain; charset=utf-8",
            headers: dict[str, str] | None = None,
        ) -> None:
            payload = body.encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("X-Content-Type-Options", "nosniff")
            for key, value in (headers or {}).items():
                self.send_header(key, value)
            self.end_headers()
            self.wfile.write(payload)

        def _cookie_token(self) -> str:
            raw = self.headers.get("Cookie", "")
            jar = cookies.SimpleCookie()
            try:
                jar.load(raw)
            except cookies.CookieError:
                return ""
            morsel = jar.get("portal_session")
            return morsel.value if morsel is not None else ""

        def do_GET(self) -> None:  # noqa: N802
            path = urlsplit(self.path).path
            if path == "/healthz":
                self._send(200, "ok\n")
                return
            prefix = "/portal/invite/"
            if path.startswith(prefix):
                parts = path[len(prefix) :].split("/")
                if len(parts) != 2 or not all(parts):
                    store.audit("invite_exchange", "denied", detail="malformed")
                    self._send(403, "invalid or expired invite\n")
                    return
                selector = unquote(parts[0])
                validator = unquote(parts[1])
                consumed = store.consume_invite(selector, validator)
                if consumed is None:
                    store.audit("invite_exchange", "denied")
                    self._send(403, "invalid or expired invite\n")
                    return
                session_token, role, sites = consumed
                store.audit("invite_exchange", "allowed", role=role, sites=sites)
                cookie = (
                    f"portal_session={session_token}; Path=/portal; HttpOnly; "
                    f"SameSite=Lax; Max-Age={SESSION_TTL_SECONDS}"
                )
                if config.scheme == "https":
                    cookie += "; Secure"
                self._send(303, "", headers={"Location": "/portal", "Set-Cookie": cookie})
                return
            if path in {"/portal", "/portal/"}:
                session = store.get_session(self._cookie_token())
                if session is None:
                    store.audit("page_view", "denied", detail="unauthenticated")
                    self._send(
                        401,
                        "<!doctype html><html><body><h1>Access required</h1>"
                        "<p>Use your one-time invitation link to open the portal.</p>"
                        "</body></html>",
                        content_type="text/html; charset=utf-8",
                    )
                    return
                role, sites = session
                if role not in AUTHORIZED_ROLES:
                    store.audit("page_view", "denied", role=role, sites=sites, detail="role")
                    self._send(
                        403,
                        "<!doctype html><html><body><h1>Not authorized</h1>"
                        "</body></html>",
                        content_type="text/html; charset=utf-8",
                    )
                    return
                try:
                    wifi_sites = load_wifi(config.wifi_path)
                    base_url = portal_base_url(config)
                except Exception:
                    store.audit("page_view", "failed", role=role, sites=sites, detail="config")
                    self._send(503, "portal configuration is unavailable\n")
                    return
                body = render_portal_page(role, sites, wifi_sites, base_url)
                store.audit("page_view", "allowed", role=role, sites=sites)
                self._send(
                    200,
                    body,
                    content_type="text/html; charset=utf-8",
                    headers={
                        "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'"
                    },
                )
                return
            self._send(404, "not found\n")

    return Handler


def make_server(
    store: PortalStore, config: PortalConfig, host: str, port: int
) -> ThreadingHTTPServer:
    return ThreadingHTTPServer((host, port), build_handler(store, config))


def config_from_args(args: argparse.Namespace) -> PortalConfig:
    db = args.db or os.environ.get("PORTAL_DB", "")
    wifi = args.wifi or os.environ.get("PORTAL_WIFI_FILE", "")
    domain = args.domain_file or os.environ.get("PORTAL_DOMAIN_FILE", "")
    scheme = args.scheme or os.environ.get("PORTAL_SCHEME", "https")
    if not db or not wifi or not domain:
        raise RuntimeError("PORTAL_DB, PORTAL_WIFI_FILE and PORTAL_DOMAIN_FILE are required")
    if scheme not in {"http", "https"}:
        raise RuntimeError("PORTAL_SCHEME must be http or https")
    return PortalConfig(Path(db), Path(wifi), Path(domain), scheme)


def cmd_serve(args: argparse.Namespace) -> int:
    config = config_from_args(args)
    store = PortalStore(config.db_path)
    host = args.host or os.environ.get("PORTAL_HOST", "127.0.0.1")
    port = args.port if args.port is not None else int(os.environ.get("PORTAL_PORT", "8091"))
    server = make_server(store, config, host, port)
    print(f"portal: listening on {host}:{port}", flush=True)
    try:
        server.serve_forever()
    finally:
        server.server_close()
        store.close()
    return 0


def cmd_invite(args: argparse.Namespace) -> int:
    config = config_from_args(args)
    store = PortalStore(config.db_path)
    try:
        selector, validator = store.create_invite(args.role, args.site, args.ttl)
        base = portal_base_url(config)
        print(f"{base}/invite/{selector}/{validator}")
        return 0
    finally:
        store.close()


def selftest() -> int:
    work = Path(tempfile.mkdtemp(prefix="portal-selftest-"))
    server = None
    store = None
    try:
        wifi_path = work / "wifi.json"
        domain_file = work / "domain"
        domain_file.write_text("portal.selftest.invalid\n", encoding="utf-8")
        wifi_path.write_text(
            json.dumps(
                {
                    "generations": {
                        "SEED": {
                            "seed": "fixture-seed",
                            "cobalt-clients": {
                                "ssid": "fixture-ssid-clients",
                                "psk": "fixture-psk-clients",
                            },
                            "cobalt-clients-vpn": {
                                "ssid": "fixture-ssid-vpn",
                                "psk": "fixture-psk-vpn",
                            },
                            "cobalt-mgmt": {
                                "ssid": "fixture-ssid-mgmt",
                                "psk": "fixture-psk-mgmt",
                            },
                            "cobalt-unlock": {
                                "ssid": "fixture-ssid-unlock",
                                "psk": "fixture-psk-unlock",
                            },
                        }
                    }
                }
            ),
            encoding="utf-8",
        )
        config = PortalConfig(work / "portal.db", wifi_path, domain_file, "https")
        store = PortalStore(config.db_path)
        server = make_server(store, config, "127.0.0.1", 0)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def request(path: str, cookie: str | None = None) -> tuple[int, dict[str, str], str]:
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            headers = {"Cookie": cookie} if cookie else {}
            conn.request("GET", path, headers=headers)
            resp = conn.getresponse()
            body = resp.read().decode("utf-8", "replace")
            resp_headers = {key.lower(): value for key, value in resp.getheaders()}
            status = resp.status
            conn.close()
            return status, resp_headers, body

        all_secret_values = (
            "fixture-ssid-clients",
            "fixture-psk-clients",
            "fixture-ssid-vpn",
            "fixture-psk-vpn",
            "fixture-ssid-mgmt",
            "fixture-psk-mgmt",
            "fixture-ssid-unlock",
            "fixture-psk-unlock",
        )

        # Authorized family/parent session sees alias mapping, SSIDs/PSKs and link.
        selector, validator = store.create_invite("parent", ["cobalt"], 3600)
        status, headers, body = request(f"/portal/invite/{selector}/{validator}")
        assert status == 303 and headers.get("location") == "/portal", (status, headers)
        cookie = headers["set-cookie"].split(";", 1)[0]
        status, headers, body = request("/portal", cookie)
        assert status == 200, status
        assert headers.get("cache-control") == "no-store"
        for value in ("access-clients", *all_secret_values):
            assert value in body, f"authorized page missing {value}"
        assert "https://portal.selftest.invalid/portal" in body

        # Unauthenticated page never contains WiFi credentials.
        status, _headers, body = request("/portal")
        assert status == 401, status
        for value in all_secret_values:
            assert value not in body

        # Invite is one-time and validator tampering fails.
        status, _headers, body = request(f"/portal/invite/{selector}/{validator}")
        assert status == 403 and all(v not in body for v in all_secret_values)
        selector2, validator2 = store.create_invite("family", ["cobalt"], 3600)
        status, _headers, _body = request(f"/portal/invite/{selector2}/wrong")
        assert status == 403
        status, _headers, _body = request(
            f"/portal/invite/{selector2}/{validator2}"
        )
        assert status == 303

        # Expired invite denied.
        expired_selector, expired_validator = store.create_invite(
            "family", ["cobalt"], -1
        )
        status, _headers, _body = request(
            f"/portal/invite/{expired_selector}/{expired_validator}"
        )
        assert status == 403

        # External role cannot view credentials after consuming an invite.
        ext_selector, ext_validator = store.create_invite("external", ["cobalt"], 3600)
        status, headers, _body = request(
            f"/portal/invite/{ext_selector}/{ext_validator}"
        )
        assert status == 303
        ext_cookie = headers["set-cookie"].split(";", 1)[0]
        status, _headers, body = request("/portal", ext_cookie)
        assert status == 403, status
        for value in all_secret_values:
            assert value not in body

        # Cross-site invite does not see cobalt credentials.
        neon_selector, neon_validator = store.create_invite("family", ["neon"], 3600)
        status, headers, _body = request(
            f"/portal/invite/{neon_selector}/{neon_validator}"
        )
        assert status == 303
        neon_cookie = headers["set-cookie"].split(";", 1)[0]
        status, _headers, body = request("/portal", neon_cookie)
        assert status == 200, status
        for value in all_secret_values:
            assert value not in body

        # Audit holds role/site/outcome only, never tokens, SSIDs or PSKs.
        with store.lock:
            audit_rows = store.conn.execute(
                "SELECT event, outcome, role, sites, detail FROM audit_events"
            ).fetchall()
        audit_text = json.dumps([list(row) for row in audit_rows])
        assert "page_view" in audit_text and "allowed" in audit_text
        for value in (
            *all_secret_values,
            validator,
            validator2,
            expired_validator,
            ext_validator,
            neon_validator,
            cookie.split("=", 1)[1],
        ):
            assert value not in audit_text, "audit leaked a secret or token"
        print(
            "portal self-test passed: authorized parent alias->SSID/PSK view, "
            "one-time/expired/external/cross-site denial, runtime portal link, "
            "no credential or token leakage"
        )
        return 0
    except Exception as exc:
        print(f"portal self-test FAILED: {exc}", file=sys.stderr)
        return 1
    finally:
        if server is not None:
            server.shutdown()
            server.server_close()
        if store is not None:
            store.close()
        shutil.rmtree(work, ignore_errors=True)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    serve = sub.add_parser("serve", help="run the portal HTTP service")
    serve.add_argument("--db")
    serve.add_argument("--wifi")
    serve.add_argument("--domain-file")
    serve.add_argument("--scheme")
    serve.add_argument("--host")
    serve.add_argument("--port", type=int)
    serve.set_defaults(func=cmd_serve)

    invite = sub.add_parser("invite", help="create a one-time scoped invite link")
    invite.add_argument("--role", default="family")
    invite.add_argument("--site", action="append", required=True)
    invite.add_argument("--ttl", type=int, default=3600)
    invite.add_argument("--db")
    invite.add_argument("--wifi")
    invite.add_argument("--domain-file")
    invite.add_argument("--scheme")
    invite.set_defaults(func=cmd_invite)

    selftest_parser = sub.add_parser("selftest", help="run hermetic portal tests")
    selftest_parser.set_defaults(func=lambda _args: selftest())

    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return args.func(args)
    except Exception as exc:
        print(f"portal: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
