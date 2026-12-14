#!/usr/bin/env python3
"""Admin and client surfaces of the autonomous pentesting service.

One process serves both surfaces; the Host header decides which one:

    admin.<domain>          the operator's area
    <32-hex-id>.<domain>    one client's own area
    anything else           404

That split is the whole routing contract: the cluster routes a one-label
wildcard at this Service (Traefik turns `*.<domain>` into a HostRegexp because
client identifiers are created after deployment), so the application is the only
place that can tell the operator area from a client area.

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
import os
import re
import secrets
import sqlite3
import struct
import time
import urllib.parse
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

ADMIN_PASSWORD_HASH = os.environ.get("ADMIN_PASSWORD_HASH", "")
ADMIN_TOTP_SECRET = os.environ.get("ADMIN_TOTP_SECRET", "")
SESSION_SECRET = os.environ.get("SESSION_SECRET", "").encode()

CLIENT_ID_RE = re.compile(r"^[0-9a-f]{32}$")
SESSION_TTL_SECONDS = 8 * 3600
TOTP_STEP = 30
TOTP_DIGITS = 6


# --- password and totp ------------------------------------------------------

def hash_password(password: str) -> str:
    """scrypt, PHC-ish encoding so the stored form is self-describing."""
    n, r, p = 2**14, 8, 1
    salt = secrets.token_bytes(16)
    digest = hashlib.scrypt(password.encode(), salt=salt, n=n, r=r, p=p,
                            dklen=32)
    return "scrypt${}${}${}${}${}".format(
        n, r, p,
        base64.b64encode(salt).decode(),
        base64.b64encode(digest).decode(),
    )


def verify_password(password: str, stored: str) -> bool:
    try:
        scheme, n, r, p, salt_b64, digest_b64 = stored.split("$")
    except ValueError:
        return False
    if scheme != "scrypt":
        return False
    salt = base64.b64decode(salt_b64)
    expected = base64.b64decode(digest_b64)
    got = hashlib.scrypt(password.encode(), salt=salt, n=int(n), r=int(r),
                         p=int(p), dklen=len(expected))
    return hmac.compare_digest(got, expected)


def totp(secret: str, at: int | None = None) -> str:
    """RFC 6238 over a base32 secret."""
    key = base64.b32decode(secret.upper() + "=" * (-len(secret) % 8))
    counter = int((at if at is not None else time.time()) // TOTP_STEP)
    mac = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
    offset = mac[-1] & 0x0F
    code = (struct.unpack(">I", mac[offset:offset + 4])[0] & 0x7FFFFFFF) % (10 ** TOTP_DIGITS)
    return str(code).zfill(TOTP_DIGITS)


def verify_totp(secret: str, code: str) -> bool:
    if not secret or not re.fullmatch(r"[0-9]{6}", code):
        return False
    now = time.time()
    return any(hmac.compare_digest(totp(secret, now + drift), code)
               for drift in (-TOTP_STEP, 0, TOTP_STEP))


# --- state ------------------------------------------------------------------

def connect() -> sqlite3.Connection:
    os.makedirs(DATA_DIR, exist_ok=True)
    db = sqlite3.connect(DB_PATH, timeout=10)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA journal_mode=WAL")
    return db


def init_db() -> None:
    with connect() as db:
        db.executescript(
            """
            CREATE TABLE IF NOT EXISTS clients (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              password_hash TEXT NOT NULL,
              status TEXT NOT NULL DEFAULT 'active',
              created_at INTEGER NOT NULL,
              runtime_state TEXT NOT NULL DEFAULT 'stopped',
              data_state TEXT NOT NULL DEFAULT 'locked',
              app_health TEXT NOT NULL DEFAULT 'unknown',
              rep_last_attempt INTEGER,
              rep_last_success INTEGER,
              rep_outcome TEXT NOT NULL DEFAULT 'never',
              guest_version TEXT NOT NULL DEFAULT 'unassigned',
              app_version TEXT NOT NULL DEFAULT 'unassigned'
            );
            CREATE TABLE IF NOT EXISTS sessions (
              token TEXT PRIMARY KEY,
              surface TEXT NOT NULL,
              subject TEXT NOT NULL,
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


def audit(db: sqlite3.Connection, actor: str, action: str, target: str,
          outcome: str) -> None:
    db.execute(
        "INSERT INTO audit (at, actor, action, target, outcome) VALUES (?,?,?,?,?)",
        (int(time.time()), actor, action, target, outcome),
    )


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


# --- request handling -------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "admin-app"

    def log_message(self, fmt: str, *args: object) -> None:  # noqa: D401
        print("%s %s" % (self.address_string(), fmt % args), flush=True)

    # -- helpers ----------------------------------------------------------

    def _send(self, status: int, body: bytes, content_type: str = "text/html; charset=utf-8",
              extra: dict[str, str] | None = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Cache-Control", "no-store")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _redirect(self, location: str, extra: dict[str, str] | None = None) -> None:
        headers = {"Location": location}
        headers.update(extra or {})
        self._send(303, b"", extra=headers)

    def _form(self) -> dict[str, str]:
        length = int(self.headers.get("Content-Length") or 0)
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
            "SELECT surface, subject, expires_at FROM sessions WHERE token=?",
            (token,),
        ).fetchone()
        if row is None or row["expires_at"] < time.time():
            return None
        # The cookie is only a session for the surface and subject it was made
        # for; replaying it anywhere else authenticates nothing.
        if row["surface"] != surface or row["subject"] != (subject or "admin"):
            return None
        return row

    def _login(self, db: sqlite3.Connection, surface: str, subject: str,
               actor: str) -> None:
        token = secrets.token_urlsafe(32)
        db.execute(
            "INSERT INTO sessions (token, surface, subject, expires_at) VALUES (?,?,?,?)",
            (token, surface, subject, int(time.time()) + SESSION_TTL_SECONDS),
        )
        db.commit()
        audit(db, actor, "login", surface, "ok")
        db.commit()
        cookie = "sid={}; Path=/; HttpOnly; SameSite=Lax; Max-Age={}".format(
            token, SESSION_TTL_SECONDS)
        self._redirect("/", extra={"Set-Cookie": cookie})

    def _logout(self, db: sqlite3.Connection) -> None:
        token = self._cookie("sid")
        if token:
            db.execute("DELETE FROM sessions WHERE token=?", (token,))
            db.commit()
        self._redirect("/", extra={"Set-Cookie": "sid=; Path=/; HttpOnly; Max-Age=0"})

    # -- dispatch ---------------------------------------------------------

    def do_GET(self) -> None:
        self._handle("GET")

    def do_POST(self) -> None:
        self._handle("POST")

    def do_HEAD(self) -> None:
        self._handle("GET")

    def _handle(self, method: str) -> None:
        path = urllib.parse.urlsplit(self.path).path

        # The kubelet probe dials the pod directly with a pod IP as Host.
        if path == "/healthz":
            self._send(200, b"ok\n", content_type="text/plain; charset=utf-8")
            return

        surface = surface_for_host(self.headers.get("Host", ""))
        if surface is None:
            self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
            return
        kind, subject = surface

        with connect() as db:
            if kind == "admin":
                self._admin(db, method, path)
            else:
                self._client(db, method, path, subject)

    # -- admin surface ----------------------------------------------------

    def _admin(self, db: sqlite3.Connection, method: str, path: str) -> None:
        session = self._session(db, "admin", None)

        if path == "/login" and method == "POST":
            form = self._form()
            password = form.get("password", "")
            code = form.get("totp", "").strip()
            if (ADMIN_PASSWORD_HASH and ADMIN_TOTP_SECRET
                    and verify_password(password, ADMIN_PASSWORD_HASH)
                    and verify_totp(ADMIN_TOTP_SECRET, code)):
                self._login(db, "admin", "admin", "admin")
            else:
                audit(db, "admin", "login", "admin", "denied")
                db.commit()
                self._admin_login("That password and code combination is not valid.")
            return
        if path == "/logout" and method == "POST":
            self._logout(db)
            return

        if session is None:
            self._admin_login()
            return

        if path == "/" and method == "GET":
            self._admin_dashboard(db)
            return
        if path == "/clients" and method == "POST":
            self._admin_create(db)
            return
        match = re.fullmatch(r"/clients/([0-9a-f]{32})(?:/(suspend|resume|delete))?", path)
        if match and method == "GET" and not match.group(2):
            self._admin_client(db, match.group(1))
            return
        if match and method == "POST" and match.group(2):
            self._admin_mutate(db, match.group(1), match.group(2))
            return
        self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")

    def _admin_login(self, error: str | None = None) -> None:
        body = ('<p class="muted">Operator area.</p>')
        if error:
            body += f'<p class="err">{esc(error)}</p>'
        body += (
            '<form method="post" action="/login">'
            '<p><label>Password <input type="password" name="password" '
            'autocomplete="current-password" required></label></p>'
            '<p><label>Authenticator code <input name="totp" inputmode="numeric" '
            'autocomplete="one-time-code" required></label></p>'
            '<button type="submit">Sign in</button></form>'
        )
        self._send(401 if error else 200, page("Operator sign in", body))

    def _admin_dashboard(self, db: sqlite3.Connection) -> None:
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
            '<label>New client name <input name="name" required></label> '
            '<button type="submit">Create client</button></form>'
            '<form method="post" action="/logout"><button type="submit">Sign out</button></form>'
        )
        self._send(200, page("Operator area", body))

    def _admin_create(self, db: sqlite3.Connection) -> None:
        name = self._form().get("name", "").strip()[:80]
        if not name:
            self._redirect("/")
            return
        client_id = secrets.token_hex(16)
        password = secrets.token_urlsafe(12)
        db.execute(
            "INSERT INTO clients (id, name, password_hash, created_at) VALUES (?,?,?,?)",
            (client_id, name, hash_password(password), int(time.time())),
        )
        audit(db, "admin", "client.create", client_id, "ok")
        db.commit()
        body = (
            f"<p>Created <strong>{esc(name)}</strong>.</p>"
            f"<p>Client id: <code>{esc(client_id)}</code></p>"
            f"<p>Initial password (shown once): <code>{esc(password)}</code></p>"
            '<p class="muted">The client area is served at '
            f"<code>https://{esc(client_id)}.{esc(WEB_DOMAINS[0] if WEB_DOMAINS else '')}/</code></p>"
            '<p><a href="/">Back to the operator area</a></p>'
        )
        self._send(200, page("Client created", body))

    def _admin_client(self, db: sqlite3.Connection, client_id: str) -> None:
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
            body += (f'<form method="post" action="/clients/{esc(client_id)}/{action}">'
                     f'<button type="submit">{action.capitalize()} client</button></form>')
        body += '<p><a href="/">Back to the operator area</a></p>'
        self._send(200, page(f"Client {row['name']}", body))

    def _admin_mutate(self, db: sqlite3.Connection, client_id: str,
                      action: str) -> None:
        row = db.execute("SELECT id, status FROM clients WHERE id=?", (client_id,)).fetchone()
        if row is None:
            self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
            return
        if action == "delete":
            db.execute("DELETE FROM clients WHERE id=?", (client_id,))
            db.execute("DELETE FROM sessions WHERE subject=?", (client_id,))
            outcome = "ok"
        elif action == "suspend":
            db.execute("UPDATE clients SET status='suspended', runtime_state='stopped' WHERE id=?",
                       (client_id,))
            db.execute("DELETE FROM sessions WHERE subject=?", (client_id,))
            outcome = "ok"
        else:
            db.execute("UPDATE clients SET status='active' WHERE id=?", (client_id,))
            outcome = "ok"
        audit(db, "admin", f"client.{action}", client_id, outcome)
        db.commit()
        self._redirect(f"/clients/{client_id}")

    # -- client surface ---------------------------------------------------

    def _client(self, db: sqlite3.Connection, method: str, path: str,
                client_id: str | None) -> None:
        assert client_id is not None
        row = db.execute("SELECT * FROM clients WHERE id=?", (client_id,)).fetchone()
        if row is None:
            # An id nobody created is indistinguishable from a host that is not
            # ours: the client area must not confirm identifiers.
            self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
            return

        session = self._session(db, "client", client_id)

        if path == "/login" and method == "POST":
            password = self._form().get("password", "")
            if row["status"] == "active" and verify_password(password, row["password_hash"]):
                self._login(db, "client", client_id, client_id)
            else:
                audit(db, client_id, "login", client_id, "denied")
                db.commit()
                self._client_login(row, "That password is not valid.")
            return
        if path == "/logout" and method == "POST":
            self._logout(db)
            return
        if path != "/":
            self._send(404, b"not found\n", content_type="text/plain; charset=utf-8")
            return

        if session is None:
            self._client_login(row)
            return
        if row["status"] != "active":
            self._logout(db)
            return
        self._client_status(row)

    def _client_login(self, row: sqlite3.Row, error: str | None = None) -> None:
        body = f"<p>Client area for {esc(row['name'])}.</p>"
        if row["status"] != "active":
            body = "<p>This client is suspended. Contact the operator.</p>"
        else:
            if error:
                body += f'<p class="err">{esc(error)}</p>'
            body += (
                '<form method="post" action="/login">'
                '<label>Password <input type="password" name="password" '
                'autocomplete="current-password" required></label> '
                '<button type="submit">Sign in</button></form>'
            )
        self._send(401 if error else 200, page("Client sign in", body))

    def _client_status(self, row: sqlite3.Row) -> None:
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
        body += '<form method="post" action="/logout"><button type="submit">Sign out</button></form>'
        self._send(200, page(f"Client area — {row['name']}", body))


def main() -> int:
    init_db()
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"admin-app listening on :{PORT} for {WEB_DOMAINS}", flush=True)
    server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
