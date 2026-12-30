#!/usr/bin/env python3
"""Operator mail lane for inbound P-issues and infra health alerts.

All mailbox domains, addresses, credentials and account identifiers are read at
runtime from decrypted SOPS env files. Nothing here stores or logs raw message
bodies, sender addresses, credentials, private URLs or full addresses.
"""

from __future__ import annotations

import argparse
import email
import email.parser
import email.policy
import hashlib
import imaplib
import json
import os
import re
import shlex
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
from datetime import datetime, timedelta, timezone
from pathlib import Path

DEFAULT_STATE_DIR = "/persist/agent-queue"
DEFAULT_MAILBOX_ENV = "/run/secrets/mail-lane-mailbox-env"
DEFAULT_ISSUE_ACCOUNT_ENV = "/run/secrets/mail-lane-issue-account-env"
DEFAULT_INFRA_ACCOUNT_ENV = "/run/secrets/mail-lane-infra-account-env"
DEFAULT_ALERT_CMD = "secret-alert-mail"
DEFAULT_MAX_MESSAGES = 200

EMAIL_RE = re.compile(
    r"(?<![A-Za-z0-9.!#$%&'*+/=?^_`{|}~-])"
    r"[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@"
    r"[A-Za-z0-9.-]+\.[A-Za-z]{2,}"
)
URL_RE = re.compile(r"[A-Za-z][A-Za-z0-9+.-]*://[^\s'\"<>]+")
CREDENTIAL_RE = re.compile(
    r"(?i)\b(password|passwd|token|secret|api[_-]?key|authorization)\s*[:=]\s*\S+"
)
LONG_TOKEN_RE = re.compile(r"\b[A-Za-z0-9+/=_-]{32,}\b")
CANONICAL_PRIORITY_RE = re.compile(r"\bP(\d{3})\b", re.IGNORECASE)
LEGACY_PRIORITY_RE = re.compile(r"\bP([0-3])\b", re.IGNORECASE)
SEVERITY_RE = re.compile(r"\bsev(?:erity)?[\s:#-]*([0-3])\b", re.IGNORECASE)
LEGACY_PRIORITY_BAND = {"0": 0, "1": 100, "2": 200, "3": 200}


def now_utc() -> datetime:
    return datetime.now(timezone.utc)


def iso(value: datetime) -> str:
    return value.astimezone(timezone.utc).replace(microsecond=0).isoformat()


def parse_iso(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def sanitize_text(value: object, limit: int = 200) -> str:
    text = " ".join(str(value).split())
    text = CREDENTIAL_RE.sub(lambda m: f"{m.group(1)}=<redacted>", text)
    text = URL_RE.sub("<url>", text)
    text = EMAIL_RE.sub("<address>", text)
    text = LONG_TOKEN_RE.sub("<redacted>", text)
    return text[:limit]


def parse_env_file(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].strip()
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in {"'", '"'}:
            quote = value[0]
            value = value[1:-1]
            if quote == '"':
                value = value.replace(r"\n", "\n").replace(r"\r", "\r").replace(r"\t", "\t")
                value = value.replace(r'\"', '"').replace(r"\\", "\\")
        values[key] = value
    return values


def append_audit(path: Path, record: dict) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(record, sort_keys=True) + "\n")
    except OSError as exc:
        print(f"mail-lane: audit write failed: {sanitize_text(exc)}", file=sys.stderr)


def load_json(path: Path, default: object) -> object:
    if not path.is_file():
        return default
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return default


def save_json_atomic(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    tmp.replace(path)


def state_dir_from_env(environment: dict[str, str]) -> Path:
    return Path(environment.get("MAIL_LANE_STATE_DIR", DEFAULT_STATE_DIR))


def audit_file_from_env(environment: dict[str, str]) -> Path:
    return Path(
        environment.get("MAIL_LANE_AUDIT_FILE", str(state_dir_from_env(environment) / "mail-lane.jsonl"))
    )


def issue_store_path(environment: dict[str, str]) -> Path:
    return state_dir_from_env(environment) / "p-issues.json"


def classify_priority(subject: str, body: str) -> str:
    for text in (subject, body):
        match = CANONICAL_PRIORITY_RE.search(text)
        if match:
            return canonical_priority(int(match.group(1)))
        match = LEGACY_PRIORITY_RE.search(text)
        if match:
            return canonical_priority(LEGACY_PRIORITY_BAND[match.group(1)])
        match = SEVERITY_RE.search(text)
        if match:
            return canonical_priority(LEGACY_PRIORITY_BAND[match.group(1)])
    lowered = f"{subject}\n{body[:2000]}".casefold()
    if any(word in lowered for word in ("outage", "critical", "data loss", "security incident")):
        return canonical_priority(0)
    if any(word in lowered for word in ("broken", "failure", "failed", "error", "down")):
        return canonical_priority(100)
    return canonical_priority(200)


def is_automated_message(message: email.message.Message) -> bool:
    auto = str(message.get("Auto-Submitted", "")).strip().lower()
    if auto and auto != "no":
        return True
    precedence = str(message.get("Precedence", "")).strip().lower()
    if precedence in {"bulk", "list", "junk"}:
        return True
    return False


def message_text(message: email.message.Message, limit: int = 4000) -> str:
    parts: list[str] = []
    for part in message.walk():
        if part.is_multipart() or part.get_content_disposition() == "attachment":
            continue
        if part.get_content_type() != "text/plain":
            continue
        try:
            content = part.get_content()
        except (LookupError, UnicodeError):
            payload = part.get_payload(decode=True) or b""
            content = payload.decode("utf-8", errors="replace")
        if isinstance(content, str):
            parts.append(content)
        if sum(len(item) for item in parts) >= limit:
            break
    return "\n".join(parts)[:limit]


def analyze_issue_message(raw: bytes, received_at: datetime) -> dict | None:
    message = email.parser.BytesParser(policy=email.policy.default).parsebytes(raw)
    if is_automated_message(message):
        return None
    subject = str(message.get("Subject", "") or "")
    body = message_text(message)
    message_id = str(message.get("Message-ID", "") or "").strip()
    if message_id:
        dedup_key = "mid:" + message_id.casefold()
    else:
        dedup_key = "raw:" + hashlib.sha256(raw).hexdigest()
    content_hash = hashlib.sha256(
        ("\0".join([str(message.get("From", "")), subject, " ".join(body.split())])).encode(
            "utf-8", errors="replace"
        )
    ).hexdigest()[:32]
    from_hash = hashlib.sha256(
        str(message.get("From", "")).encode("utf-8", errors="replace")
    ).hexdigest()[:16]
    return {
        "id": hashlib.sha256(dedup_key.encode("utf-8")).hexdigest()[:24],
        "message_id_hash": hashlib.sha256(message_id.encode("utf-8")).hexdigest()[:24]
        if message_id
        else None,
        "content_hash": content_hash,
        "priority": classify_priority(subject, body),
        "subject": sanitize_text(subject, 140) or "(no subject)",
        "from_hash": from_hash,
        "status": "queued",
        "queued_at": iso(received_at),
        "first_seen_at": iso(received_at),
        "last_seen_at": iso(received_at),
        "seen_count": 1,
        "alert_count": 0,
    }


def canonical_priority(number: int) -> str:
    return f"P{number:03d}"


def normalize_priority(value: object) -> str:
    """Normalize canonical PXXX (and migrate legacy short bands) to P000-P999."""
    text = str(value or "").strip()
    match = re.fullmatch(r"[Pp](\d{3})", text)
    if match:
        return canonical_priority(int(match.group(1)))
    match = re.fullmatch(r"[Pp]([0-3])", text)
    if match:
        return canonical_priority(LEGACY_PRIORITY_BAND[match.group(1)])
    return ""


def load_issues(path: Path) -> dict:
    data = load_json(path, {"version": 1, "issues": {}})
    if not isinstance(data, dict):
        return {"version": 1, "issues": {}}
    issues = data.get("issues")
    if not isinstance(issues, dict):
        data["issues"] = {}
    data.setdefault("version", 1)
    changed = False
    for item in data["issues"].values():
        if not isinstance(item, dict) or "priority" not in item:
            continue
        normalized = normalize_priority(item.get("priority"))
        if normalized and normalized != item.get("priority"):
            item["priority"] = normalized
            changed = True
    if changed and path.is_file():
        save_json_atomic(path, data)
    return data


def ingest_messages(ledger: dict, raw_messages: list[bytes], received_at: datetime) -> dict:
    issues = ledger.setdefault("issues", {})
    existing_content = {
        item.get("content_hash") for item in issues.values() if isinstance(item, dict)
    }
    result = {"seen": len(raw_messages), "added": 0, "duplicate": 0, "ignored": 0}
    for raw in raw_messages:
        item = analyze_issue_message(raw, received_at)
        if item is None:
            result["ignored"] += 1
            continue
        issue_id = item["id"]
        if issue_id in issues or item["content_hash"] in existing_content:
            existing = issues.get(issue_id)
            if isinstance(existing, dict):
                existing["last_seen_at"] = iso(received_at)
                existing["seen_count"] = int(existing.get("seen_count", 0)) + 1
            result["duplicate"] += 1
            continue
        issues[issue_id] = item
        existing_content.add(item["content_hash"])
        result["added"] += 1
    ledger["updated_at"] = iso(received_at)
    return result


def imap_config(account: dict[str, str], mailbox: dict[str, str], environment: dict[str, str]) -> tuple[str, int, str, str, str]:
    host = (
        environment.get("MAIL_LANE_IMAP_HOST", "").strip()
        or account.get("MAIL_ACCOUNT_IMAP_HOST", "").strip()
        or mailbox.get("MAILBOX_IMAP_HOST", "").strip()
        or mailbox.get("MAILBOX_MAIL_HOST", "").strip()
    )
    port_text = (
        environment.get("MAIL_LANE_IMAP_PORT", "").strip()
        or account.get("MAIL_ACCOUNT_IMAP_PORT", "").strip()
        or mailbox.get("MAILBOX_IMAP_PORT", "").strip()
        or "993"
    )
    domain = mailbox.get("MAILBOX_DOMAIN", "").strip()
    localpart = account.get("MAIL_ACCOUNT_LOCALPART", "").strip()
    username = account.get("MAIL_ACCOUNT_USERNAME", "").strip() or (
        f"{localpart}@{domain}" if localpart and domain else ""
    )
    password = account.get("MAIL_ACCOUNT_PASSWORD", "")
    security = environment.get("MAIL_LANE_IMAP_SECURITY", "ssl").strip().lower()
    if not host or not username or not password:
        raise RuntimeError("issue mailbox IMAP runtime configuration is incomplete")
    if security not in {"ssl", "plain"}:
        raise RuntimeError("unsupported MAIL_LANE_IMAP_SECURITY")
    return host, int(port_text), username, password, security


def fetch_issue_messages(environment: dict[str, str]) -> list[bytes]:
    mailbox = parse_env_file(
        Path(environment.get("MAIL_LANE_MAILBOX_ENV", DEFAULT_MAILBOX_ENV))
    )
    account = parse_env_file(
        Path(environment.get("MAIL_LANE_ISSUE_ACCOUNT_ENV", DEFAULT_ISSUE_ACCOUNT_ENV))
    )
    host, port, username, password, security = imap_config(account, mailbox, environment)
    if security == "ssl":
        imap = imaplib.IMAP4_SSL(host, port, timeout=20, ssl_context=ssl.create_default_context())
    else:
        imap = imaplib.IMAP4(host, port, timeout=20)
    try:
        imap.login(username, password)
        imap.select("INBOX", readonly=True)
        typ, data = imap.uid("SEARCH", None, "ALL")
        if typ != "OK" or not data or not data[0]:
            return []
        uids = data[0].split()
        max_messages = int(environment.get("MAIL_LANE_MAX_MESSAGES", DEFAULT_MAX_MESSAGES))
        messages: list[bytes] = []
        for uid in uids[-max_messages:]:
            typ, fetched = imap.uid("FETCH", uid, "(BODY.PEEK[])")
            if typ != "OK":
                continue
            for chunk in fetched or []:
                if isinstance(chunk, tuple) and len(chunk) >= 2 and isinstance(chunk[1], bytes):
                    messages.append(chunk[1])
                    break
        return messages
    finally:
        try:
            imap.logout()
        except Exception:
            pass


def send_lane_alert(
    environment: dict[str, str],
    *,
    kind: str,
    subject: str,
    body: str,
    task_id: str,
    priority: str,
    include_infra: bool = False,
) -> tuple[bool, str]:
    command = shlex.split(environment.get("MAIL_LANE_ALERT_CMD", DEFAULT_ALERT_CMD))
    if not command:
        return False, "alert command is empty"
    command.extend(
        [
            "--kind",
            kind,
            "--tool",
            "mail-lane",
            "--target",
            kind,
            "--task-id",
            task_id,
            "--priority",
            priority,
            "--audit-file",
            str(audit_file_from_env(environment)),
            "--subject",
            subject,
            "--body",
            body,
        ]
    )
    if environment.get("MAIL_LANE_RECIPIENT_MODE", "") == "issue-mailbox":
        command.append("--issue-mailbox-only")
    elif include_infra:
        command.append("--include-infra")
    try:
        proc = subprocess.run(command, text=True, capture_output=True, timeout=60, env=environment)
    except Exception as exc:
        return False, sanitize_text(exc)
    if proc.returncode != 0:
        return False, sanitize_text(proc.stderr or proc.stdout or f"exit {proc.returncode}")
    return True, "sent"


def sync_issues(environment: dict[str, str], *, received_at: datetime | None = None) -> int:
    received_at = received_at or now_utc()
    audit_file = audit_file_from_env(environment)
    store_path = issue_store_path(environment)
    try:
        raw_messages = fetch_issue_messages(environment)
        ledger = load_issues(store_path)
        result = ingest_messages(ledger, raw_messages, received_at)
        save_json_atomic(store_path, ledger)
        append_audit(
            audit_file,
            {
                "timestamp": iso(received_at),
                "event": "issue_mail_sync",
                "status": "ok",
                **result,
                "total": len(ledger.get("issues", {})),
            },
        )
        print(
            f"mail-lane issue sync: seen={result['seen']} added={result['added']} "
            f"duplicate={result['duplicate']} ignored={result['ignored']}"
        )
        return 0
    except Exception as exc:
        detail = sanitize_text(exc)
        append_audit(
            audit_file,
            {
                "timestamp": iso(received_at),
                "event": "issue_mail_sync",
                "status": "failed",
                "error": detail,
            },
        )
        print(f"mail-lane issue sync failed: {detail}", file=sys.stderr)
        return 1


def issue_priority_rank(priority: str) -> int:
    normalized = normalize_priority(priority)
    if not normalized:
        return 9
    number = int(normalized[1:])
    if number < 100:
        return 0
    if number < 200:
        return 1
    return 2


def aging_alert(environment: dict[str, str], *, now: datetime | None = None) -> int:
    now = now or now_utc()
    audit_file = audit_file_from_env(environment)
    store_path = issue_store_path(environment)
    threshold_hours = float(environment.get("MAIL_LANE_ISSUE_ALERT_AFTER_HOURS", "24"))
    cooldown_hours = float(environment.get("MAIL_LANE_ISSUE_ALERT_COOLDOWN_HOURS", "24"))
    ledger = load_issues(store_path)
    issues = ledger.get("issues", {})
    due: list[tuple[str, dict, float]] = []
    for issue_id, item in issues.items():
        if not isinstance(item, dict):
            continue
        if item.get("status", "queued") not in {"queued", "unaccepted"}:
            continue
        if item.get("progress_at"):
            continue
        queued_text = item.get("queued_at") or item.get("first_seen_at")
        if not queued_text:
            continue
        try:
            age_hours = (now - parse_iso(str(queued_text))).total_seconds() / 3600.0
        except ValueError:
            continue
        if age_hours < threshold_hours:
            continue
        last_alert = item.get("last_alert_at")
        if last_alert:
            try:
                since_alert = (now - parse_iso(str(last_alert))).total_seconds() / 3600.0
            except ValueError:
                since_alert = cooldown_hours
            if since_alert < cooldown_hours:
                continue
        due.append((issue_id, item, age_hours))

    if not due:
        append_audit(
            audit_file,
            {
                "timestamp": iso(now),
                "event": "issue_aging",
                "status": "ok",
                "aged": 0,
                "notified": 0,
            },
        )
        return 0

    due.sort(key=lambda row: (issue_priority_rank(str(row[1].get("priority", ""))), row[0]))
    highest = normalize_priority(due[0][1].get("priority", "P200")) or canonical_priority(200)
    subject = f"[s-agents][issue aging] {len(due)} queued P-issue(s) over {threshold_hours:g}h"
    lines = [
        "Queued/unaccepted P-issues have had no progress for longer than the aging threshold.",
        "",
        f"time: {iso(now)}",
        f"threshold_hours: {threshold_hours:g}",
        f"count: {len(due)}",
        "",
    ]
    for issue_id, item, age_hours in due:
        lines.append(
            f"- id={issue_id} priority={item.get('priority', 'unknown')} "
            f"age_hours={age_hours:.1f} status={item.get('status', 'queued')} "
            f"subject={sanitize_text(item.get('subject', ''), 140)}"
        )
    lines.extend(["", "No secret values, addresses or private URLs are included in this alert."])
    ok, note = send_lane_alert(
        environment,
        kind="issue-aging",
        subject=subject,
        body="\n".join(lines),
        task_id="p-issues",
        priority=highest,
    )
    if ok:
        for issue_id, item, _ in due:
            item["last_alert_at"] = iso(now)
            item["alert_count"] = int(item.get("alert_count", 0)) + 1
        ledger["updated_at"] = iso(now)
        save_json_atomic(store_path, ledger)
    append_audit(
        audit_file,
        {
            "timestamp": iso(now),
            "event": "issue_aging",
            "status": "sent" if ok else "failed",
            "aged": len(due),
            "notified": len(due) if ok else 0,
            "issue_ids": [row[0] for row in due],
            **({"error": note} if not ok else {}),
        },
    )
    if not ok:
        print(f"mail-lane aging alert failed: {note}", file=sys.stderr)
        return 1
    print(f"mail-lane aging alert sent for {len(due)} aged P-issue(s)")
    return 0


def get_field(data: object, field: str) -> object:
    current = data
    for part in field.split("."):
        if not isinstance(current, dict) or part not in current:
            raise KeyError(field)
        current = current[part]
    return current


def run_declarative_check(check: dict, environment: dict[str, str]) -> tuple[str, str] | None:
    check_id = str(check.get("id", "unnamed"))
    kind = check.get("kind")
    timeout = float(check.get("timeout", 30))
    if kind == "file_absent":
        path = Path(str(check.get("path", "")))
        if path.exists():
            return check_id, f"{check_id}: marker exists: {sanitize_text(path)}"
        return None
    if kind in {"command_output_empty", "command_exit_zero"}:
        command = [str(part) for part in check.get("command", [])]
        if not command:
            return check_id, f"{check_id}: empty command"
        try:
            proc = subprocess.run(
                command, text=True, capture_output=True, timeout=timeout, env=environment
            )
        except Exception as exc:
            return check_id, f"{check_id}: {sanitize_text(exc)}"
        if kind == "command_exit_zero":
            if proc.returncode != 0:
                detail = sanitize_text((proc.stderr or proc.stdout or "").strip() or f"exit {proc.returncode}", 240)
                return check_id, f"{check_id}: exit {proc.returncode}: {detail}"
            return None
        if proc.returncode != 0:
            detail = sanitize_text((proc.stderr or proc.stdout or "").strip() or f"exit {proc.returncode}", 240)
            return check_id, f"{check_id}: check command failed ({proc.returncode}): {detail}"
        output = (proc.stdout or "").strip()
        if output:
            return check_id, f"{check_id}: {sanitize_text(output, 300)}"
        return None
    if kind in {"json_field_equals", "jsonl_last_field"}:
        path = Path(str(check.get("path", "")))
        field = str(check.get("field", ""))
        expected = check.get("expected")
        missing_ok = bool(check.get("missing_ok", True))
        if not path.is_file():
            if missing_ok:
                return None
            return check_id, f"{check_id}: missing state file: {sanitize_text(path)}"
        try:
            if kind == "jsonl_last_field":
                last = None
                for line in path.read_text(encoding="utf-8").splitlines():
                    if line.strip():
                        last = json.loads(line)
                if last is None:
                    raise ValueError("empty jsonl")
                actual = get_field(last, field)
            else:
                actual = get_field(json.loads(path.read_text(encoding="utf-8")), field)
        except Exception as exc:
            return check_id, f"{check_id}: cannot read {field}: {sanitize_text(exc)}"
        if actual != expected:
            return check_id, f"{check_id}: {field}={str(actual)[:120]} expected={str(expected)[:120]}"
        return None
    return check_id, f"{check_id}: unsupported check kind"


def load_checks(environment: dict[str, str], checks_file: str | None = None) -> list[dict]:
    path_text = checks_file or environment.get("MAIL_LANE_INFRA_CHECKS_FILE", "")
    if not path_text:
        return []
    path = Path(path_text)
    data = json.loads(path.read_text(encoding="utf-8"))
    checks = data.get("checks", []) if isinstance(data, dict) else data
    if not isinstance(checks, list):
        raise RuntimeError("infra checks config must be a list or {checks: [...]}")
    return [check for check in checks if isinstance(check, dict)]


def infra_check(environment: dict[str, str], *, checks_file: str | None = None, now: datetime | None = None) -> int:
    now = now or now_utc()
    audit_file = audit_file_from_env(environment)
    state_path = state_dir_from_env(environment) / "infra-check-state.json"
    cooldown = float(environment.get("MAIL_LANE_INFRA_ALERT_COOLDOWN_SECONDS", "21600"))
    try:
        checks = load_checks(environment, checks_file)
    except Exception as exc:
        detail = sanitize_text(exc)
        append_audit(
            audit_file,
            {
                "timestamp": iso(now),
                "event": "infra_check",
                "status": "config-error",
                "error": detail,
            },
        )
        print(f"mail-lane infra config error: {detail}", file=sys.stderr)
        return 1

    failures: list[tuple[str, str]] = []
    for check in checks:
        failure = run_declarative_check(check, environment)
        if failure is not None:
            failures.append(failure)

    previous = load_json(state_path, {"failures": {}})
    previous_failures = previous.get("failures", {}) if isinstance(previous, dict) else {}
    if not isinstance(previous_failures, dict):
        previous_failures = {}
    next_failures: dict[str, dict] = {}
    due: list[tuple[str, str]] = []
    for check_id, detail in failures:
        prior = previous_failures.get(check_id, {})
        if not isinstance(prior, dict):
            prior = {}
        last_alert = prior.get("last_alert_at")
        should_alert = True
        if last_alert:
            try:
                should_alert = (now - parse_iso(str(last_alert))).total_seconds() >= cooldown
            except ValueError:
                should_alert = True
        next_failures[check_id] = {
            "first_seen_at": prior.get("first_seen_at", iso(now)),
            "last_alert_at": last_alert,
            "detail": detail,
        }
        if should_alert:
            due.append((check_id, detail))

    alerted = False
    alert_note = ""
    if due:
        failed_ids = [row[0] for row in failures]
        context = environment.get("MAIL_LANE_CONTEXT", "s-agents")
        subject = f"[{context}][infra] critical infrastructure check failure ({len(failures)})"
        lines = [
            f"Critical infrastructure checks on {context} failed.",
            "",
            f"time: {iso(now)}",
            f"failed_count: {len(failures)}",
            "",
        ]
        for check_id, detail in failures:
            lines.append(f"- {sanitize_text(detail, 320)}")
        lines.extend(
            [
                "",
                f"failed_ids: {', '.join(failed_ids)}",
                "No secret values, addresses or private URLs are included in this alert.",
            ]
        )
        ok, alert_note = send_lane_alert(
            environment,
            kind="infra-failure",
            subject=subject,
            body="\n".join(lines),
            task_id="infra-health",
            priority="P000",
            include_infra=True,
        )
        if ok:
            alerted = True
            for check_id in failed_ids:
                next_failures[check_id]["last_alert_at"] = iso(now)
        else:
            print(f"mail-lane infra alert failed: {alert_note}", file=sys.stderr)

    save_json_atomic(
        state_path,
        {
            "updated_at": iso(now),
            "failures": next_failures,
        },
    )
    append_audit(
        audit_file,
        {
            "timestamp": iso(now),
            "event": "infra_check",
            "status": "pass" if not failures else ("fail-alerted" if alerted else "fail-suppressed"),
            "checks": len(checks),
            "failed_ids": [row[0] for row in failures],
            "alerted": alerted,
            **({"error": alert_note} if alert_note and not alerted else {}),
        },
    )
    if failures:
        print(
            f"mail-lane infra check: {len(failures)} failure(s), "
            f"{'alert sent' if alerted else 'alert suppressed or failed'}"
        )
    else:
        print(f"mail-lane infra check: ok ({len(checks)} checks)")
    return 0 if not failures or alerted or not due else 1


def start_mock_imap(messages: list[bytes]):
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(5)
    listener.settimeout(0.2)
    port = listener.getsockname()[1]
    stop = threading.Event()

    def handle(conn: socket.socket) -> None:
        with conn:
            conn.sendall(b"* OK mock IMAP ready\r\n")
            reader = conn.makefile("rb")
            for raw in reader:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                if not line:
                    continue
                parts = line.split()
                if len(parts) < 2:
                    continue
                tag, command = parts[0], parts[1].upper()
                if command == "CAPABILITY":
                    conn.sendall(b"* CAPABILITY IMAP4rev1\r\n" + f"{tag} OK CAPABILITY completed\r\n".encode())
                elif command in {"LOGIN", "SELECT", "EXAMINE"}:
                    conn.sendall(f"{tag} OK {command} completed\r\n".encode())
                elif command == "UID" and len(parts) >= 3:
                    sub = parts[2].upper()
                    if sub == "SEARCH":
                        ids = " ".join(str(i) for i in range(1, len(messages) + 1))
                        conn.sendall(
                            f"* SEARCH {ids}\r\n{tag} OK UID SEARCH completed\r\n".encode()
                        )
                    elif sub == "FETCH" and len(parts) >= 4:
                        uid = int(parts[3])
                        payload = messages[uid - 1]
                        header = (
                            f"* {uid} FETCH (UID {uid} BODY[] {{{len(payload)}}}\r\n"
                        ).encode()
                        conn.sendall(header + payload + b")\r\n" + f"{tag} OK UID FETCH completed\r\n".encode())
                    else:
                        conn.sendall(f"{tag} BAD unsupported UID\r\n".encode())
                elif command == "LOGOUT":
                    conn.sendall(f"* BYE mock logout\r\n{tag} OK LOGOUT completed\r\n".encode())
                    break
                else:
                    conn.sendall(f"{tag} OK {command} completed\r\n".encode())

    def serve() -> None:
        while not stop.is_set():
            try:
                conn, _ = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            handle(conn)

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    return listener, port, stop, thread


def start_mock_smtp():
    received: list[dict] = []
    lock = threading.Lock()
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(5)
    listener.settimeout(0.2)
    port = listener.getsockname()[1]
    stop = threading.Event()

    def handle(conn: socket.socket) -> None:
        with conn:
            f = conn.makefile("rwb", buffering=0)
            f.write(b"220 mock ESMTP\r\n")
            data_mode = False
            data_lines: list[bytes] = []
            meta: dict[str, object] = {"rcpt_to": []}
            for raw in f:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                if data_mode:
                    if line == ".":
                        data_mode = False
                        with lock:
                            received.append(
                                {"data": b"\n".join(data_lines).decode("utf-8", "replace"), **meta}
                            )
                        data_lines = []
                        meta = {"rcpt_to": []}
                        f.write(b"250 OK\r\n")
                    else:
                        data_lines.append(raw.rstrip(b"\r\n"))
                    continue
                upper = line.upper()
                if upper.startswith("EHLO") or upper.startswith("HELO"):
                    f.write(b"250-mock\r\n250 OK\r\n")
                elif upper.startswith("MAIL FROM"):
                    meta["mail_from"] = line.split(":", 1)[1].strip()
                    f.write(b"250 OK\r\n")
                elif upper.startswith("RCPT TO"):
                    recipients = meta["rcpt_to"]
                    if isinstance(recipients, list):
                        recipients.append(line.split(":", 1)[1].strip())
                    f.write(b"250 OK\r\n")
                elif upper == "DATA":
                    data_mode = True
                    f.write(b"354 End data with <CR><LF>.<CR><LF>\r\n")
                elif upper == "QUIT":
                    f.write(b"221 Bye\r\n")
                    break
                elif upper.startswith("RSET"):
                    meta = {"rcpt_to": []}
                    f.write(b"250 OK\r\n")
                else:
                    f.write(b"250 OK\r\n")

    def serve() -> None:
        while not stop.is_set():
            try:
                conn, _ = listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            threading.Thread(target=handle, args=(conn,), daemon=True).start()

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    return listener, port, received, stop, thread


def selftest() -> int:
    work = Path(tempfile.mkdtemp(prefix="mail-lane-selftest-"))
    saved_env = os.environ.copy()
    imap_listener = None
    smtp_listener = None
    imap_stop = None
    smtp_stop = None
    try:
        state_dir = work / "state"
        state_dir.mkdir(parents=True)
        secret_alert = Path(
            os.environ.get(
                "MAIL_LANE_SECRET_ALERT_SOURCE",
                str(
                    Path(__file__).resolve().parent
                    / "../../../nixos/virtual-machine/nixos-shell-vm/s-agents/secret-alert-mail.py"
                ),
            )
        ).resolve()
        assert secret_alert.is_file(), "secret-alert-mail.py source is unavailable"

        smtp_listener, smtp_port, received, smtp_stop, _ = start_mock_smtp()

        account_env = work / "sender-account.env"
        account_env.write_text(
            "MAIL_ACCOUNT_LOCALPART=alert\n"
            "MAIL_ACCOUNT_SERVER=false\n"
            "MAIL_ACCOUNT_SMTP_HOST=127.0.0.1\n",
            encoding="utf-8",
        )
        mailbox_env = work / "sender-mailbox.env"
        mailbox_env.write_text(
            "MAILBOX_DOMAIN=selftest.localhost\n"
            "MAILBOX_CATCHALL=operator\n"
            "MAILBOX_MAIL_HOST=mail.selftest.localhost\n",
            encoding="utf-8",
        )
        operator_mailbox_env = work / "operator-mailbox.env"
        operator_mailbox_env.write_text(
            "MAILBOX_DOMAIN=selftest.localhost\nMAILBOX_CATCHALL=operator\n",
            encoding="utf-8",
        )
        infra_account_env = work / "infra-account.env"
        infra_account_env.write_text(
            "MAIL_ACCOUNT_LOCALPART=infra-role\nMAIL_ACCOUNT_SERVER=false\n",
            encoding="utf-8",
        )
        infra_mailbox_env = work / "infra-mailbox.env"
        infra_mailbox_env.write_text("MAILBOX_DOMAIN=selftest.localhost\n", encoding="utf-8")

        raw_messages = [
            (
                b"From: alice@selftest.localhost\r\n"
                b"To: issues@selftest.localhost\r\n"
                b"Subject: [P000] line down\r\n"
                b"Message-ID: <issue-1@selftest.localhost>\r\n"
                b"Date: Mon, 29 Dec 2026 10:00:00 +0000\r\n"
                b"\r\n"
                b"password=hunter2 see https://private.selftest.localhost/path?token=abc\r\n"
                b"contact bob@selftest.localhost\r\n"
            ),
            (
                b"From: alice@selftest.localhost\r\n"
                b"To: issues@selftest.localhost\r\n"
                b"Subject: [P000] line down\r\n"
                b"Message-ID: <issue-1@selftest.localhost>\r\n"
                b"Date: Mon, 29 Dec 2026 10:00:00 +0000\r\n"
                b"\r\n"
                b"password=hunter2 see https://private.selftest.localhost/path?token=abc\r\n"
                b"contact bob@selftest.localhost\r\n"
            ),
            (
                b"From: carol@selftest.localhost\r\n"
                b"To: issues@selftest.localhost\r\n"
                b"Subject: [P200] docs typo\r\n"
                b"Message-ID: <issue-2@selftest.localhost>\r\n"
                b"Date: Mon, 29 Dec 2026 11:00:00 +0000\r\n"
                b"\r\n"
                b"small typo in docs, token=supersecret\r\n"
            ),
            (
                b"From: daemon@selftest.localhost\r\n"
                b"To: issues@selftest.localhost\r\n"
                b"Subject: automatic reply\r\n"
                b"Message-ID: <auto-1@selftest.localhost>\r\n"
                b"Auto-Submitted: auto-replied\r\n"
                b"\r\n"
                b"out of office\r\n"
            ),
        ]
        imap_listener, imap_port, imap_stop, _ = start_mock_imap(raw_messages)
        issue_account_env = work / "issue-account.env"
        issue_account_env.write_text(
            "MAIL_ACCOUNT_LOCALPART=issues-role\n"
            "MAIL_ACCOUNT_PASSWORD=not-a-real-secret\n"
            "MAIL_ACCOUNT_SERVER=true\n"
            "MAIL_ACCOUNT_CLIENT=true\n",
            encoding="utf-8",
        )
        issue_mailbox_env = work / "issue-mailbox.env"
        issue_mailbox_env.write_text(
            "MAILBOX_DOMAIN=selftest.localhost\n"
            "MAILBOX_MAIL_HOST=mail.selftest.localhost\n",
            encoding="utf-8",
        )
        env = os.environ.copy()
        env.update(
            {
                "MAIL_LANE_STATE_DIR": str(state_dir),
                "MAIL_LANE_MAILBOX_ENV": str(issue_mailbox_env),
                "MAIL_LANE_ISSUE_ACCOUNT_ENV": str(issue_account_env),
                "MAIL_LANE_INFRA_ACCOUNT_ENV": str(infra_account_env),
                "MAIL_LANE_IMAP_SECURITY": "plain",
                "MAIL_LANE_IMAP_HOST": "127.0.0.1",
                "MAIL_LANE_IMAP_PORT": str(imap_port),
                "MAIL_LANE_ALERT_CMD": f"{shlex.quote(sys.executable)} {shlex.quote(str(secret_alert))}",
                "SECRET_ALERT_ACCOUNT_ENV": str(account_env),
                "SECRET_ALERT_MAILBOX_ENV": str(mailbox_env),
                "SECRET_ALERT_OPERATOR_MAILBOX_ENV": str(operator_mailbox_env),
                "SECRET_ALERT_OPERATOR_FILE": str(work / "absent-operator"),
                "SECRET_ALERT_INFRA_ACCOUNT_ENV": str(infra_account_env),
                "SECRET_ALERT_INFRA_MAILBOX_ENV": str(infra_mailbox_env),
                "SECRET_ALERT_SMTP_HOST": "127.0.0.1",
                "SECRET_ALERT_SMTP_PORT": str(smtp_port),
                "SECRET_ALERT_SMTP_SECURITY": "plain",
                "SECRET_ALERT_SMTP_URL": "",
                "SECRET_ALERT_TO": "",
                "SECRET_ALERT_OPERATOR_EMAIL": "",
            }
        )

        base_time = datetime(2026, 12, 29, 12, 0, tzinfo=timezone.utc)
        rc = sync_issues(env, received_at=base_time)
        assert rc == 0, "issue sync failed"
        rc = sync_issues(env, received_at=base_time + timedelta(minutes=1))
        assert rc == 0, "second issue sync failed"
        ledger_path = state_dir / "p-issues.json"
        ledger = json.loads(ledger_path.read_text(encoding="utf-8"))
        issues = ledger["issues"]
        assert len(issues) == 2, f"expected 2 deduplicated issues, got {len(issues)}"
        assert classify_priority("[P000] outage", "") == "P000"
        assert classify_priority("[P100] preprod broken", "") == "P100"
        assert classify_priority("[P200] wishlist", "") == "P200"
        assert classify_priority("[P999] someday", "") == "P999"
        assert classify_priority("[P1] legacy subject", "") == "P100"
        assert classify_priority("severity 0", "") == "P000"
        assert classify_priority("nothing urgent", "docs typo") == "P200"
        legacy_ledger = work / "legacy-p-issues.json"
        legacy_ledger.write_text(
            json.dumps(
                {
                    "version": 1,
                    "issues": {
                        "legacy-0": {"priority": "P0", "subject": "old"},
                        "legacy-1": {"priority": "P1", "subject": "old"},
                        "legacy-3": {"priority": "P3", "subject": "old"},
                    },
                }
            ),
            encoding="utf-8",
        )
        migrated = load_issues(legacy_ledger)
        migrated_priorities = {
            key: value["priority"] for key, value in migrated["issues"].items()
        }
        assert migrated_priorities == {
            "legacy-0": "P000",
            "legacy-1": "P100",
            "legacy-3": "P200",
        }, migrated_priorities
        assert '"P3"' not in legacy_ledger.read_text(encoding="utf-8")
        priorities = sorted(item["priority"] for item in issues.values())
        assert priorities == ["P000", "P200"], priorities
        ledger_text = ledger_path.read_text(encoding="utf-8")
        for forbidden in (
            "hunter2",
            "supersecret",
            "alice@selftest.localhost",
            "bob@selftest.localhost",
            "private.selftest.localhost",
            "password=abc",
        ):
            assert forbidden not in ledger_text, f"issue store leaked {forbidden!r}"

        # Aging: one issue older than 24h, one recent. One alert total, then no spam.
        items = list(issues.values())
        p0 = next(item for item in items if item["priority"] == "P000")
        p2 = next(item for item in items if item["priority"] == "P200")
        p0["queued_at"] = iso(base_time - timedelta(hours=25))
        p2["queued_at"] = iso(base_time - timedelta(hours=1))
        save_json_atomic(ledger_path, ledger)
        rc = aging_alert(env, now=base_time)
        assert rc == 0, "aging alert failed"
        assert len(received) == 1, f"expected 1 aging alert, got {len(received)}"
        aging_mail = received[-1]["data"]
        assert "To: operator@selftest.localhost" in aging_mail, aging_mail
        assert "infra-role@selftest.localhost" not in aging_mail
        assert "issue aging" in aging_mail
        rc = aging_alert(env, now=base_time + timedelta(hours=1))
        assert rc == 0, "second aging check failed"
        assert len(received) == 1, "aging alert repeated within cooldown"
        p0["status"] = "accepted"
        p0["progress_at"] = iso(base_time + timedelta(hours=2))
        p2["queued_at"] = iso(base_time + timedelta(hours=24))
        save_json_atomic(ledger_path, ledger)
        rc = aging_alert(env, now=base_time + timedelta(hours=30))
        assert rc == 0
        assert len(received) == 1, "accepted issue still alerted"

        # Infra failure: declarative checks fail, alert goes to operator and infra address, no spam.
        checks_file = work / "checks.json"
        checks_file.write_text(
            json.dumps(
                {
                    "checks": [
                        {
                            "id": "failed-unit",
                            "kind": "command_output_empty",
                            "command": ["sh", "-c", "echo failed.service"],
                        },
                        {
                            "id": "queue-paused",
                            "kind": "file_absent",
                            "path": str(work / "PAUSE"),
                        },
                        {
                            "id": "healthy",
                            "kind": "command_exit_zero",
                            "command": ["true"],
                        },
                    ]
                }
            ),
            encoding="utf-8",
        )
        (work / "PAUSE").write_text("paused\n", encoding="utf-8")
        before = len(received)
        rc = infra_check(env, checks_file=str(checks_file), now=base_time)
        assert rc == 0, "infra check returned failure"
        assert len(received) == before + 1, "expected one infra alert"
        infra = received[-1]
        infra_mail = infra["data"]
        assert "Subject: [s-agents][infra]" in infra_mail, infra_mail
        assert "operator@selftest.localhost" in infra_mail
        assert "infra-role@selftest.localhost" in infra_mail
        rcpts = " ".join(infra["rcpt_to"])
        assert "operator@selftest.localhost" in rcpts and "infra-role@selftest.localhost" in rcpts, rcpts
        assert "failed-unit" in infra_mail and "queue-paused" in infra_mail
        assert "healthy" not in infra_mail
        rc = infra_check(env, checks_file=str(checks_file), now=base_time + timedelta(minutes=5))
        assert rc == 0
        assert len(received) == before + 1, "infra alert repeated within cooldown"
        (work / "PAUSE").unlink()
        (work / "checks.json").write_text(
            json.dumps({"checks": [{"id": "healthy", "kind": "command_exit_zero", "command": ["true"]}]}),
            encoding="utf-8",
        )
        rc = infra_check(env, checks_file=str(checks_file), now=base_time + timedelta(minutes=10))
        assert rc == 0
        assert len(received) == before + 1

        # Missing/decrypt-failed operator secret: infra-check fails closed (no send,
        # sanitized error, no address/domain leak), and recovery still works.
        fail_checks = work / "fail-checks.json"
        fail_checks.write_text(
            json.dumps(
                {
                    "checks": [
                        {
                            "id": "failed-unit",
                            "kind": "command_output_empty",
                            "command": ["sh", "-c", "echo failed.service"],
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )
        operators = [
            name
            for name in (
                "SECRET_ALERT_OPERATOR_MAILBOX_ENV",
                "SECRET_ALERT_OPERATOR_EMAIL",
                "SECRET_ALERT_TO",
                "SECRET_ALERT_OPERATOR_FILE",
                "SECRET_ALERT_RECIPIENT_FILE",
                "SECRET_ALERT_MAILBOX_ENV",
            )
            if name in env
        ]
        saved_operator = {name: env.pop(name) for name in operators}
        saved_infra = env.pop("SECRET_ALERT_INFRA_ACCOUNT_ENV", None)
        cold_env = dict(env)
        cold_env["MAIL_LANE_STATE_DIR"] = str(work / "state-missing-secret")
        cold_env["SECRET_ALERT_OPERATOR_MAILBOX_ENV"] = str(work / "absent-operator-mailbox")
        cold_env["SECRET_ALERT_MAILBOX_ENV"] = str(work / "absent-sender-mailbox")
        Path(cold_env["MAIL_LANE_STATE_DIR"]).mkdir(parents=True, exist_ok=True)
        before_secret = len(received)
        rc = infra_check(cold_env, checks_file=str(fail_checks), now=base_time + timedelta(minutes=20))
        assert rc == 1, f"infra check should fail closed when operator secret missing, got {rc}"
        assert len(received) == before_secret, "infra alert sent despite missing operator secret"
        failed_audit = (
            Path(cold_env["MAIL_LANE_STATE_DIR"]) / "mail-lane.jsonl"
        ).read_text(encoding="utf-8")
        for forbidden in ("operator@selftest.localhost", "selftest.localhost", "infra-role@"):
            assert forbidden not in failed_audit, f"fail-closed audit leaked {forbidden!r}"
        env.update(saved_operator)
        if saved_infra is not None:
            env["SECRET_ALERT_INFRA_ACCOUNT_ENV"] = saved_infra
        recovery_env = dict(env)
        recovery_env["MAIL_LANE_STATE_DIR"] = str(work / "state-missing-secret")
        rc = infra_check(recovery_env, checks_file=str(fail_checks), now=base_time + timedelta(minutes=30))
        assert rc == 0, "recovery after secret restore failed"
        assert len(received) == before_secret + 1, "recovery after secret restore sent no alert"

        audit_text = (state_dir / "mail-lane.jsonl").read_text(encoding="utf-8")
        all_text = ledger_path.read_text(encoding="utf-8") + "\n" + audit_text
        for forbidden in (
            "operator@selftest.localhost",
            "infra-role@selftest.localhost",
            "alice@selftest.localhost",
            "private.selftest.localhost",
            "hunter2",
            "supersecret",
        ):
            assert forbidden not in all_text, f"audit/store leaked {forbidden!r}"
        for record in [json.loads(line) for line in audit_text.splitlines() if line.strip()]:
            assert "to" not in record, "email audit must use recipient roles, not addresses"
        print(
            "mail-lane self-test passed: mock IMAP issue parsing/classification, "
            "dedup/no secret leakage, 24h aging alert with cooldown, declarative "
            "infra checks routed to operator+infra runtime SOPS recipients, no spam, "
            "missing operator secret fails closed without value leakage and recovers"
        )
        return 0
    except Exception as exc:
        print(f"mail-lane self-test FAILED: {sanitize_text(exc)}", file=sys.stderr)
        return 1
    finally:
        if imap_stop is not None:
            imap_stop.set()
        if smtp_stop is not None:
            smtp_stop.set()
        for listener in (imap_listener, smtp_listener):
            if listener is not None:
                try:
                    listener.close()
                except OSError:
                    pass
        os.environ.clear()
        os.environ.update(saved_env)
        shutil.rmtree(work, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--selftest", action="store_true")
    subparsers = parser.add_subparsers(dest="command")
    subparsers.add_parser("sync-issues", help="fetch and classify inbound issue mail")
    subparsers.add_parser("aging", help="alert on aged queued/unaccepted P-issues")
    infra_parser = subparsers.add_parser("infra-check", help="run declarative infra health checks")
    infra_parser.add_argument("--checks-file", default="")
    args = parser.parse_args(argv)
    if args.selftest:
        return selftest()
    environment = os.environ.copy()
    if args.command == "sync-issues":
        return sync_issues(environment)
    if args.command == "aging":
        return aging_alert(environment)
    if args.command == "infra-check":
        return infra_check(environment, checks_file=args.checks_file or None)
    parser.print_help()
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
