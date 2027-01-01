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
from urllib.parse import parse_qs, unquote, urlsplit
import urllib.parse

# The deterministic rule engine lives with the mail classifier; the portal and
# the classifier share one contract. Resolve it from the source tree so the
# portal stays runnable standalone.
try:
    from profiles.nixos.mail.classifier import rules as mail_rules
except ImportError:  # deployed single-file / selftest path
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "mail" / "classifier"))
    try:
        import rules as mail_rules
    except ImportError:
        mail_rules = None

DOMAIN_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$")
AUTHORIZED_ROLES = {"operator", "family", "parent"}
RULE_EDIT_ROLES = {"operator"}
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
CREATE TABLE IF NOT EXISTS mail_rules (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  domain TEXT,
  sender TEXT,
  subject TEXT,
  destination TEXT NOT NULL,
  sorted_folder TEXT,
  priority INTEGER NOT NULL DEFAULT 0,
  override INTEGER NOT NULL DEFAULT 0,
  confidence REAL NOT NULL DEFAULT 0,
  note TEXT,
  version INTEGER NOT NULL DEFAULT 1,
  enabled INTEGER NOT NULL DEFAULT 1,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  updated_by TEXT
);
CREATE TABLE IF NOT EXISTS mail_rule_versions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  rule_id INTEGER NOT NULL,
  version INTEGER NOT NULL,
  domain TEXT,
  sender TEXT,
  subject TEXT,
  destination TEXT NOT NULL,
  sorted_folder TEXT,
  priority INTEGER NOT NULL DEFAULT 0,
  override INTEGER NOT NULL DEFAULT 0,
  confidence REAL NOT NULL DEFAULT 0,
  note TEXT,
  enabled INTEGER NOT NULL DEFAULT 1,
  created_at INTEGER NOT NULL,
  created_by TEXT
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

    # --- operator mail sorting rules -------------------------------------------------
    # The rules live in this private database, never in repository plaintext.

    _RULE_COLUMNS = (
        "id, domain, sender, subject, destination, sorted_folder, priority, "
        "override, confidence, note, version, enabled, created_at, updated_at, updated_by"
    )

    def list_rules(self) -> list[dict]:
        with self.lock:
            rows = self.conn.execute(
                f"SELECT {self._RULE_COLUMNS} FROM mail_rules ORDER BY priority DESC, id DESC"
            ).fetchall()
        return [dict(row) for row in rows]

    def get_rule(self, rule_id: int) -> dict | None:
        with self.lock:
            row = self.conn.execute(
                f"SELECT {self._RULE_COLUMNS} FROM mail_rules WHERE id=?", (rule_id,)
            ).fetchone()
        return dict(row) if row else None

    def rule_versions(self, rule_id: int) -> list[dict]:
        with self.lock:
            rows = self.conn.execute(
                "SELECT * FROM mail_rule_versions WHERE rule_id=? ORDER BY version DESC, id DESC",
                (rule_id,),
            ).fetchall()
        return [dict(row) for row in rows]

    def _insert_rule_version(self, rule: dict, created_by: str | None) -> None:
        self.conn.execute(
            "INSERT INTO mail_rule_versions(rule_id, version, domain, sender, subject, "
            "destination, sorted_folder, priority, override, confidence, note, enabled, "
            "created_at, created_by) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (
                rule["id"],
                rule["version"],
                rule.get("domain"),
                rule.get("sender"),
                rule.get("subject"),
                rule["destination"],
                rule.get("sorted_folder"),
                rule.get("priority", 0),
                int(bool(rule.get("override"))),
                rule.get("confidence", 0.0),
                rule.get("note"),
                int(bool(rule.get("enabled", True))),
                int(time.time()),
                created_by,
            ),
        )

    def create_rule(self, fields: dict, created_by: str | None = None) -> dict:
        now = int(time.time())
        with self.lock:
            cursor = self.conn.execute(
                "INSERT INTO mail_rules(domain, sender, subject, destination, sorted_folder, "
                "priority, override, confidence, note, version, enabled, created_at, "
                "updated_at, updated_by) VALUES (?,?,?,?,?,?,?,?,?,1,?,?,?,?)",
                (
                    fields.get("domain"),
                    fields.get("sender"),
                    fields.get("subject"),
                    fields["destination"],
                    fields.get("sorted_folder"),
                    fields.get("priority", 0),
                    int(bool(fields.get("override"))),
                    fields.get("confidence", 0.0),
                    fields.get("note"),
                    int(bool(fields.get("enabled", True))),
                    now,
                    now,
                    created_by,
                ),
            )
            rule = self.get_rule(cursor.lastrowid)
            self._insert_rule_version(rule, created_by)
            self.conn.commit()
        return rule

    def update_rule(self, rule_id: int, fields: dict, updated_by: str | None = None) -> dict | None:
        now = int(time.time())
        with self.lock:
            existing = self.get_rule(rule_id)
            if existing is None:
                return None
            version = int(existing["version"]) + 1
            self.conn.execute(
                "UPDATE mail_rules SET domain=?, sender=?, subject=?, destination=?, "
                "sorted_folder=?, priority=?, override=?, confidence=?, note=?, enabled=?, "
                "version=?, updated_at=?, updated_by=? WHERE id=?",
                (
                    fields.get("domain"),
                    fields.get("sender"),
                    fields.get("subject"),
                    fields["destination"],
                    fields.get("sorted_folder"),
                    fields.get("priority", 0),
                    int(bool(fields.get("override"))),
                    fields.get("confidence", 0.0),
                    fields.get("note"),
                    int(bool(fields.get("enabled", True))),
                    version,
                    now,
                    updated_by,
                    rule_id,
                ),
            )
            rule = self.get_rule(rule_id)
            self._insert_rule_version(rule, updated_by)
            self.conn.commit()
        return rule

    def delete_rule(self, rule_id: int, deleted_by: str | None = None) -> bool:
        with self.lock:
            existing = self.get_rule(rule_id)
            if existing is None:
                return False
            self.conn.execute("DELETE FROM mail_rules WHERE id=?", (rule_id,))
            self.conn.commit()
        return True

    def rollback_rule(self, rule_id: int, version: int, acted_by: str | None = None) -> dict | None:
        with self.lock:
            target = self.conn.execute(
                "SELECT * FROM mail_rule_versions WHERE rule_id=? AND version=?",
                (rule_id, version),
            ).fetchone()
            if target is None:
                return None
            fields = {
                "domain": target["domain"],
                "sender": target["sender"],
                "subject": target["subject"],
                "destination": target["destination"],
                "sorted_folder": target["sorted_folder"],
                "priority": target["priority"],
                "override": target["override"],
                "confidence": target["confidence"],
                "note": target["note"],
                "enabled": target["enabled"],
            }
            return self.update_rule(rule_id, fields, acted_by)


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


def validate_rule_payload(form: dict, destinations: dict | None = None) -> dict:
    """Validate one operator rule edit; raises ValueError on any bad field."""
    if mail_rules is None:
        raise RuntimeError("rule engine is unavailable")
    domain_raw = (form.get("domain") or "").strip()
    sender_raw = (form.get("sender") or "").strip()
    subject_raw = (form.get("subject") or "").strip()
    if not (domain_raw or sender_raw or subject_raw):
        raise ValueError("a rule needs a domain, sender or subject")
    domain = mail_rules.validate_domain(domain_raw) if domain_raw else None
    sender = mail_rules.validate_sender(sender_raw) if sender_raw else None
    subject = mail_rules.validate_subject(subject_raw) if subject_raw else None
    destination, sorted_folder = mail_rules.validate_destination(
        form.get("destination") or "",
        form.get("sorted_folder") or "",
        destinations,
    )
    priority = mail_rules.validate_priority(form.get("priority"))
    override = str(form.get("override") or "").lower() in {"1", "true", "on", "yes"}
    confidence = mail_rules.validate_confidence(form.get("confidence"))
    note = mail_rules.validate_note(form.get("note"))
    enabled = str(form.get("enabled") or "on").lower() not in {"0", "false", "off", "no"}
    return {
        "domain": domain,
        "sender": sender,
        "subject": subject,
        "destination": destination,
        "sorted_folder": sorted_folder,
        "priority": priority,
        "override": override,
        "confidence": confidence,
        "note": note,
        "enabled": enabled,
    }


class RuleRateLimiter:
    """Small in-process token bucket for rule mutations per session."""

    def __init__(self, limit: int = 30, window_seconds: int = 60):
        self.limit = limit
        self.window_seconds = window_seconds
        self._events: dict[str, list[float]] = {}
        self._lock = threading.Lock()

    def allow(self, key: str, now: float | None = None) -> bool:
        current = time.time() if now is None else now
        with self._lock:
            stamps = [
                stamp
                for stamp in self._events.get(key, [])
                if current - stamp < self.window_seconds
            ]
            if len(stamps) >= self.limit:
                self._events[key] = stamps
                return False
            stamps.append(current)
            self._events[key] = stamps
            return True


def render_rules_page(
    role: str,
    rules: list[dict],
    csrf_token: str,
    *,
    can_edit: bool,
    editing: dict | None = None,
) -> str:
    rows: list[str] = []
    for rule in rules:
        selectors = " ".join(
            value
            for value in (
                f"domain={rule['domain']}" if rule.get("domain") else "",
                f"sender={rule['sender']}" if rule.get("sender") else "",
                f"subject={rule['subject']}" if rule.get("subject") else "",
            )
            if value
        )
        rows.append(
            "<tr>"
            f"<td>{int(rule['id'])}</td>"
            f"<td>{html.escape(selectors)}</td>"
            f"<td>{html.escape(str(rule['destination']))}"
            f"{('/' + html.escape(str(rule['sorted_folder']))) if rule.get('sorted_folder') else ''}</td>"
            f"<td>{int(rule.get('priority') or 0)}</td>"
            f"<td>{'yes' if rule.get('override') else 'no'}</td>"
            f"<td>{float(rule.get('confidence') or 0):.2f}</td>"
            f"<td>v{int(rule.get('version') or 1)}</td>"
            f"<td>{'on' if rule.get('enabled', 1) else 'off'}</td>"
            "</tr>"
        )
    editing = editing or {}
    form = (
        "<form method='post' action='/portal/rules'>"
        f"<input type='hidden' name='csrf_token' value='{html.escape(csrf_token)}'>"
        f"<input type='hidden' name='rule_id' value='{html.escape(str(editing.get('id', ''))) }'>"
        "<label>domain <input name='domain' value='" + html.escape(str(editing.get('domain') or '')) + "'></label>"
        "<label>sender <input name='sender' value='" + html.escape(str(editing.get('sender') or '')) + "'></label>"
        "<label>subject <input name='subject' value='" + html.escape(str(editing.get('subject') or '')) + "'></label>"
        "<label>destination <select name='destination'>"
        + "".join(
            f"<option value='{value}'{' selected' if (editing.get('destination') or '') == value else ''}>{value}</option>"
            for value in ("inbox", "sorted", "trash", "junk")
        )
        + "</select></label>"
        "<label>sorted_folder <input name='sorted_folder' value='" + html.escape(str(editing.get('sorted_folder') or '')) + "'></label>"
        "<label>priority <input name='priority' value='" + html.escape(str(editing.get('priority') or 0)) + "'></label>"
        "<label>override <input type='checkbox' name='override'" + (" checked" if editing.get('override') else "") + "></label>"
        "<label>confidence <input name='confidence' value='" + html.escape(str(editing.get('confidence') or 0)) + "'></label>"
        "<label>note <input name='note' value='" + html.escape(str(editing.get('note') or '')) + "'></label>"
        "<label>enabled <input type='checkbox' name='enabled'" + (" checked" if editing.get('enabled', 1) else "") + "></label>"
        "<button type='submit'>save</button></form>"
    ) if can_edit else "<p>Rules are read-only for your role.</p>"
    return (
        "<!doctype html><html><head><meta charset='utf-8'>"
        "<title>Mail Sorting Rules</title></head><body>"
        f"<h1>Mail sorting rules</h1><p>role: {html.escape(role)}</p>"
        "<table><thead><tr><th>id</th><th>selectors</th><th>destination</th>"
        "<th>priority</th><th>override</th><th>confidence</th><th>version</th>"
        "<th>enabled</th></tr></thead><tbody>"
        + "".join(rows)
        + "</tbody></table>"
        + form
        + "</body></html>"
    )


def build_handler(store: PortalStore, config: PortalConfig):
    rule_limiter = RuleRateLimiter()
    csrf_secret = secrets.token_bytes(32)

    def csrf_token_for(session_token: str) -> str:
        return hmac.new(csrf_secret, session_token.encode("utf-8"), hashlib.sha256).hexdigest()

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
            if path in {"/portal/rules", "/portal/rules/"}:
                session = store.get_session(self._cookie_token())
                if session is None:
                    store.audit("rules_view", "denied", detail="unauthenticated")
                    self._send(401, "access required\n")
                    return
                role, sites = session
                if role not in AUTHORIZED_ROLES:
                    store.audit("rules_view", "denied", role=role, sites=sites, detail="role")
                    self._send(403, "not authorized\n")
                    return
                can_edit = role in RULE_EDIT_ROLES
                rules = store.list_rules()
                token = csrf_token_for(self._cookie_token())
                body = render_rules_page(role, rules, token, can_edit=can_edit)
                store.audit("rules_view", "allowed", role=role, sites=sites)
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

        def do_POST(self) -> None:  # noqa: N802
            path = urlsplit(self.path).path
            if path not in {"/portal/rules", "/portal/rules/"}:
                self._send(404, "not found\n")
                return
            session = store.get_session(self._cookie_token())
            if session is None:
                store.audit("rules_edit", "denied", detail="unauthenticated")
                self._send(401, "access required\n")
                return
            role, sites = session
            if role not in RULE_EDIT_ROLES:
                store.audit("rules_edit", "denied", role=role, sites=sites, detail="role")
                self._send(403, "not authorized\n")
                return
            if not rule_limiter.allow(token_hash(self._cookie_token())):
                store.audit("rules_edit", "denied", role=role, sites=sites, detail="rate_limit")
                self._send(429, "slow down\n")
                return
            length = int(self.headers.get("Content-Length", "0") or "0")
            try:
                raw = self.rfile.read(length).decode("utf-8")
            except UnicodeDecodeError:
                self._send(400, "bad request\n")
                return
            form = {key: values[-1] for key, values in parse_qs(raw, keep_blank_values=True).items()}
            expected = csrf_token_for(self._cookie_token())
            if not hmac.compare_digest(expected, form.get("csrf_token", "")):
                store.audit("rules_edit", "denied", role=role, sites=sites, detail="csrf")
                self._send(403, "csrf failure\n")
                return
            actor = f"role:{role}"
            action = form.get("action", "save")
            if action in {"delete", "rollback"}:
                fields = None
            else:
                try:
                    fields = validate_rule_payload(form)
                except (ValueError, RuntimeError):
                    store.audit("rules_edit", "denied", role=role, sites=sites, detail="invalid")
                    self._send(400, "invalid rule\n")
                    return
            try:
                if action == "delete":
                    rule_id = int(form.get("rule_id") or 0)
                    store.delete_rule(rule_id, actor)
                    store.audit("rules_edit", "deleted", role=role, sites=sites, detail=f"id={rule_id}")
                elif action == "rollback":
                    rule_id = int(form.get("rule_id") or 0)
                    version = int(form.get("version") or 0)
                    store.rollback_rule(rule_id, version, actor)
                    store.audit("rules_edit", "rolled_back", role=role, sites=sites, detail=f"id={rule_id} v={version}")
                elif form.get("rule_id"):
                    rule_id = int(form.get("rule_id") or 0)
                    store.update_rule(rule_id, fields, actor)
                    store.audit("rules_edit", "updated", role=role, sites=sites, detail=f"id={rule_id}")
                else:
                    store.create_rule(fields, actor)
                    store.audit("rules_edit", "created", role=role, sites=sites)
            except sqlite3.Error:
                store.audit("rules_edit", "failed", role=role, sites=sites, detail="db")
                self._send(500, "database error\n")
                return
            self._send(303, "", headers={"Location": "/portal/rules"})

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

        # --- operator mail sorting rules WebUI ---------------------------------
        def post(path: str, data: dict, cookie: str | None) -> tuple[int, dict[str, str], str]:
            encoded = urllib.parse.urlencode(data)
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            headers = {"Content-Type": "application/x-www-form-urlencoded"}
            if cookie:
                headers["Cookie"] = cookie
            conn.request("POST", path, body=encoded, headers=headers)
            resp = conn.getresponse()
            body = resp.read().decode("utf-8", "replace")
            resp_headers = {key.lower(): value for key, value in resp.getheaders()}
            status = resp.status
            conn.close()
            return status, resp_headers, body

        # Unauthenticated rules access is denied.
        status, _headers, _body = request("/portal/rules")
        assert status == 401, status
        # A family session can read the rules page but cannot edit.
        family_selector, family_validator = store.create_invite("family", ["cobalt"], 3600)
        status, headers, _body = request(
            f"/portal/invite/{family_selector}/{family_validator}"
        )
        family_cookie = headers["set-cookie"].split(";", 1)[0]
        status, _headers, body = request("/portal/rules", family_cookie)
        assert status == 200, status
        assert "read-only" in body.lower()
        status, _headers, _body = post("/portal/rules", {"domain": "x.test"}, family_cookie)
        assert status == 403, status

        # Operator session can read and edit rules.
        op_selector, op_validator = store.create_invite("operator", ["cobalt"], 3600)
        status, headers, _body = request(
            f"/portal/invite/{op_selector}/{op_validator}"
        )
        op_cookie = headers["set-cookie"].split(";", 1)[0]
        status, _headers, body = request("/portal/rules", op_cookie)
        assert status == 200, status
        csrf = re.search(r"name='csrf_token' value='([0-9a-f]+)'", body)
        assert csrf, "rules page must carry a CSRF token"
        csrf_token = csrf.group(1)

        # CSRF violation is rejected and audited.
        status, _headers, _body = post(
            "/portal/rules",
            {
                "csrf_token": "wrong",
                "domain": "billing.example.test",
                "destination": "trash",
            },
            op_cookie,
        )
        assert status == 403, status

        # Create a rule.
        status, headers, _body = post(
            "/portal/rules",
            {
                "csrf_token": csrf_token,
                "domain": "billing.example.test",
                "destination": "sorted",
                "sorted_folder": "Invoices",
                "priority": "500",
                "confidence": "0.9",
                "note": "operator rule",
                "enabled": "on",
            },
            op_cookie,
        )
        assert status == 303, status
        rules = store.list_rules()
        assert len(rules) == 1 and rules[0]["version"] == 1, rules
        rule_id = rules[0]["id"]
        assert rules[0]["domain"] == "billing.example.test"
        assert rules[0]["sorted_folder"] == "Invoices"
        assert rules[0]["priority"] == 500

        # Validation rejects bad input without changing rules.
        status, _headers, _body = post(
            "/portal/rules",
            {"csrf_token": csrf_token, "domain": "bad domain", "destination": "trash"},
            op_cookie,
        )
        assert status == 400, status
        status, _headers, _body = post(
            "/portal/rules",
            {"csrf_token": csrf_token, "domain": "", "destination": "inbox"},
            op_cookie,
        )
        assert status == 400, status

        # Update creates version 2; rollback to version 1 restores the prior
        # content as a new version.
        status, _headers, _body = post(
            "/portal/rules",
            {
                "csrf_token": csrf_token,
                "rule_id": str(rule_id),
                "domain": "billing.example.test",
                "destination": "trash",
                "priority": "600",
                "confidence": "0.9",
                "enabled": "on",
            },
            op_cookie,
        )
        assert status == 303, status
        assert store.get_rule(rule_id)["version"] == 2
        assert store.get_rule(rule_id)["destination"] == "trash"
        status, _headers, _body = post(
            "/portal/rules",
            {
                "csrf_token": csrf_token,
                "action": "rollback",
                "rule_id": str(rule_id),
                "version": "1",
            },
            op_cookie,
        )
        assert status == 303, status
        rolled = store.get_rule(rule_id)
        assert rolled["version"] == 3 and rolled["destination"] == "sorted", rolled
        versions = [v["version"] for v in store.rule_versions(rule_id)]
        assert versions == [3, 2, 1], versions

        # Cross-context (family) session cannot edit even with a valid CSRF token.
        status, _headers, _body = post(
            "/portal/rules",
            {
                "csrf_token": csrf_token,
                "action": "delete",
                "rule_id": str(rule_id),
            },
            family_cookie,
        )
        assert status == 403, status
        assert store.get_rule(rule_id) is not None

        # Delete removes the rule for the operator.
        status, _headers, _body = post(
            "/portal/rules",
            {
                "csrf_token": csrf_token,
                "action": "delete",
                "rule_id": str(rule_id),
            },
            op_cookie,
        )
        assert status == 303, status
        assert store.get_rule(rule_id) is None

        # Audit records rule events without leaking payloads or secrets.
        with store.lock:
            audit_rows = store.conn.execute(
                "SELECT event, outcome, role, detail FROM audit_events"
            ).fetchall()
        rule_audit = [list(row) for row in audit_rows if row[0].startswith("rules_")]
        assert rule_audit, "rules edits must be audited"
        rule_audit_text = json.dumps(rule_audit)
        for value in ("operator rule", "billing.example.test", *all_secret_values, op_cookie.split("=", 1)[1]):
            assert value not in rule_audit_text, "rule audit leaked data"
        # Rate limiter allows a bounded burst and then denies.
        limiter = RuleRateLimiter(limit=2, window_seconds=60)
        assert limiter.allow("key") and limiter.allow("key")
        assert not limiter.allow("key")

        print(
            "portal self-test passed: authorized parent alias->SSID/PSK view, "
            "one-time/expired/external/cross-site denial, runtime portal link, "
            "no credential or token leakage, operator rule CRUD/versioning/rollback, "
            "CSRF/role/cross-context denial, rate limit, audit without payloads"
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
