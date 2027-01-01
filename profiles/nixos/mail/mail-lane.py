#!/usr/bin/env python3
"""Operator mail lane for inbound P-issues and infra health alerts.

All mailbox domains, addresses, credentials and account identifiers are read at
runtime from decrypted SOPS env files. Nothing here stores or logs raw message
bodies, sender addresses, credentials, private URLs or full addresses.
"""

from __future__ import annotations

import argparse
import copy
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
import traceback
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
    recipient_file: str | None = None,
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
    if recipient_file:
        command.extend(["--recipient-file", recipient_file])
    elif environment.get("MAIL_LANE_RECIPIENT_MODE", "") == "issue-mailbox":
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


REQUIRED_INTERLOCKS = (
    "scope_approved",
    "intake_valid",
    "data_unlocked",
    "llm_ready",
    "feature_enabled",
    "dependencies_healthy",
    "policy_ready",
    "target_active",
    "overlay_reachable",
)
INTERLOCK_META = {
    "scope_approved": ("operator", "approve scope"),
    "intake_valid": ("client", "complete intake and scope"),
    "data_unlocked": ("client", "unlock the data disk"),
    "llm_ready": ("operator", "configure an enabled LLM profile"),
    "feature_enabled": ("operator", "enable application feature access"),
    "dependencies_healthy": ("client", "repair the application/dependency"),
    "policy_ready": ("system", "apply the approved scope/egress policy"),
    "target_active": ("client", "enroll a target"),
    "overlay_reachable": ("system", "restore the target heartbeat/overlay"),
}
APP_LABELS = {"artex": "ARTEX", "openwebui": "Open WebUI", "pentagi": "PentAGI"}
STATUS_PLACEHOLDERS = {
    "", "n/a", "na", "none", "unknown", "unassigned", "disabled",
    "not installed", "not_installed",
}
MIN_NODE_CHECK_INTERVAL_SECONDS = 1


def _status_ts(value: object) -> int:
    if isinstance(value, bool):
        return 0
    if isinstance(value, (int, float)):
        return max(0, int(value))
    if isinstance(value, str):
        text = value.strip()
        if text.isdigit():
            return int(text)
        if text:
            try:
                return max(0, int(parse_iso(text).timestamp()))
            except ValueError:
                return 0
    return 0


def _status_placeholder(value: object) -> bool:
    return str(value or "").strip().lower() in STATUS_PLACEHOLDERS


def _status_age_detail(label: str, timestamp: int, now_ts: int) -> str:
    if timestamp <= 0:
        return f"{label} missing/never recorded"
    return f"{label} stale (age {max(0, now_ts - timestamp)}s)"


def status_thresholds(environment: dict[str, str]) -> dict[str, int]:
    def read(name: str, default: int, minimum: int = 1) -> int:
        try:
            return max(minimum, int(float(environment.get(name, str(default)))))
        except (TypeError, ValueError):
            return default

    return {
        "writer": read("MAIL_LANE_WRITER_STALE_SECONDS", 300),
        "probe": read("MAIL_LANE_PROBE_STALE_SECONDS", 1800),
        "heartbeat": read("MAIL_LANE_HEARTBEAT_STALE_SECONDS", 900),
        "replication": read("MAIL_LANE_REPLICATION_STALE_SECONDS", 900),
        "alarm_cooldown": read("MAIL_LANE_STATUS_ALARM_COOLDOWN_SECONDS", 1800),
        "recovery_max_steps": read("MAIL_LANE_STATUS_RECOVERY_MAX_STEPS", 8),
    }


def fetch_status_snapshot(environment: dict[str, str]) -> tuple[dict | None, str]:
    command_text = environment.get("MAIL_LANE_STATUS_SNAPSHOT_CMD", "").strip()
    if not command_text:
        return None, "snapshot command is not configured"
    try:
        command = shlex.split(command_text)
    except ValueError as exc:
        return None, sanitize_text(exc)
    if not command:
        return None, "snapshot command is empty"
    try:
        timeout = max(1.0, float(environment.get("MAIL_LANE_STATUS_SNAPSHOT_TIMEOUT_SECONDS", "20")))
    except ValueError:
        timeout = 20.0
    try:
        proc = subprocess.run(
            command, text=True, capture_output=True, timeout=timeout, env=environment
        )
    except Exception as exc:
        return None, sanitize_text(exc)
    if proc.returncode != 0:
        detail = sanitize_text((proc.stderr or proc.stdout or "").strip(), 160)
        message = f"snapshot read failed (rc={proc.returncode})"
        return None, message + (f": {detail}" if detail else "")
    try:
        data = json.loads(proc.stdout)
    except Exception as exc:
        return None, f"snapshot is not valid JSON: {sanitize_text(exc)}"
    if not isinstance(data, dict):
        return None, "snapshot is not a JSON object"
    if not isinstance(data.get("contexts"), list):
        return None, "snapshot contexts is not a list"
    for context in data["contexts"]:
        if not isinstance(context, dict) or not str(context.get("id") or "").strip():
            return None, "snapshot contains an invalid context entry"
    return data, ""


def snapshot_environment(snapshot: dict | None, environment: dict[str, str]) -> str:
    configured = str(environment.get("MAIL_LANE_ENVIRONMENT", "")).strip()
    if isinstance(snapshot, dict):
        raw = str(snapshot.get("environment", "")).strip()
        if raw and raw.lower() != "unknown":
            cleaned = re.sub(r"[^A-Za-z0-9._-]+", "", raw)[:32]
            if cleaned:
                return cleaned
    if configured:
        cleaned = re.sub(r"[^A-Za-z0-9._-]+", "", configured)[:32]
        if cleaned:
            return cleaned
    return "unknown"


def _target_active(context: dict) -> bool:
    target = context.get("target")
    if isinstance(target, dict) and target:
        return True
    provision = str(context.get("provision_state") or "").strip().lower()
    return provision == "provisioned"


def _context_needs_probe(context: dict) -> bool:
    if isinstance(context.get("target"), dict) and context.get("target"):
        return True
    if str(context.get("provision_state") or "").strip().lower() == "provisioned":
        return True
    apps = context.get("apps") if isinstance(context.get("apps"), dict) else {}
    for value in apps.values():
        state = value.get("state") if isinstance(value, dict) else value
        normalized = str(state or "").strip().upper()
        if normalized and normalized not in {
            "UNKNOWN", "N/A", "NA", "NONE", "STOPPED", "IDLE", "DISABLED",
            "NOT_INSTALLED",
        }:
            return True
    return False


def evaluate_stale_reasons(
    snapshot: dict,
    now_ts: int,
    thresholds: dict[str, int],
) -> list[dict]:
    reasons: list[dict] = []
    contexts = [ctx for ctx in snapshot.get("contexts", []) if isinstance(ctx, dict)]

    def add(key: str, kind: str, detail: str, owner: str, action: str,
            locator: dict, old_value: int) -> None:
        reasons.append(
            {
                "key": key,
                "kind": kind,
                "detail": sanitize_text(detail, 180),
                "owner": owner,
                "action": action,
                "locator": locator,
                "old_value": int(old_value),
            }
        )

    generated = _status_ts(snapshot.get("generated_at"))
    if generated <= 0 or now_ts - generated > thresholds["writer"]:
        add(
            "snapshot:writer", "writer",
            _status_age_detail("snapshot generated_at", generated, now_ts),
            "operator", "reconcile admin-app control-plane and snapshot writer",
            {"type": "top", "field": "generated_at"}, generated,
        )

    any_needs_probe = False
    targets_expected = False
    has_replication = False
    for context in contexts:
        context_id = str(context.get("id") or "").strip()
        if _context_needs_probe(context):
            any_needs_probe = True
            probe_ts = _status_ts(context.get("app_status_checked_at"))
            if probe_ts <= 0 or now_ts - probe_ts > thresholds["probe"]:
                add(
                    f"context:{context_id}:probe", "probe",
                    _status_age_detail(f"health probe for {sanitize_text(context_id, 60)}", probe_ts, now_ts),
                    "operator", "retry/reconcile application PackML probe and health job",
                    {"type": "context", "id": context_id, "field": "app_status_checked_at"},
                    probe_ts,
                )
        target = context.get("target") if isinstance(context.get("target"), dict) else None
        if target is not None or str(context.get("provision_state") or "").lower() == "selfhosted":
            if target is not None:
                targets_expected = True
        if target is not None:
            targets_expected = True
            heartbeat_ok = str(target.get("heartbeat_ok", "")).strip().lower() in {
                "1", "true", "yes", "on",
            }
            last_seen = _status_ts(target.get("last_seen_at"))
            last_heartbeat = _status_ts(target.get("last_heartbeat_at"))
            stale_seen = (
                last_seen <= 0
                or now_ts - last_seen > thresholds["heartbeat"]
            )
            stale_heartbeat = (
                not heartbeat_ok or last_heartbeat <= 0
                or now_ts - last_heartbeat > thresholds["heartbeat"]
            )
            if stale_seen or stale_heartbeat:
                fields = ["last_seen_at", "last_heartbeat_at"]
                old_value = max(last_seen, last_heartbeat)
                add(
                    f"context:{context_id}:heartbeat", "heartbeat",
                    _status_age_detail(f"target heartbeat for {sanitize_text(context_id, 60)}", old_value, now_ts),
                    "operator", "recover target guest-agent heartbeat pipeline",
                    {"type": "target", "id": context_id, "fields": fields},
                    old_value,
                )
        replication = context.get("replication") if isinstance(context.get("replication"), dict) else {}
        rep_state = str(replication.get("state") or "").strip().lower()
        rep_outcome = str(replication.get("outcome") or "").strip().lower()
        if (
            rep_state not in {"", "n/a", "na", "none", "never"}
            or rep_outcome not in {"", "never", "n/a", "na", "none"}
        ):
            has_replication = True

    last_probe = _status_ts(snapshot.get("last_probe_at"))
    if (
        last_probe > 0 and now_ts - last_probe > thresholds["probe"]
    ) or (last_probe <= 0 and any_needs_probe):
        add(
            "snapshot:probe", "probe",
            _status_age_detail("snapshot last_probe_at", last_probe, now_ts),
            "operator", "retry/reconcile application PackML probe and health job",
            {"type": "top", "field": "last_probe_at"}, last_probe,
        )

    last_heartbeat = _status_ts(snapshot.get("last_heartbeat_at"))
    if (
        last_heartbeat > 0 and now_ts - last_heartbeat > thresholds["heartbeat"]
    ) or (last_heartbeat <= 0 and targets_expected):
        add(
            "snapshot:heartbeat", "heartbeat",
            _status_age_detail("snapshot last_heartbeat_at", last_heartbeat, now_ts),
            "operator", "recover target guest-agent heartbeat pipeline",
            {"type": "top", "field": "last_heartbeat_at"}, last_heartbeat,
        )

    last_replication = _status_ts(snapshot.get("last_replication_success"))
    if (
        last_replication > 0 and now_ts - last_replication > thresholds["replication"]
    ) or (last_replication <= 0 and has_replication):
        add(
            "snapshot:replication", "replication",
            _status_age_detail("snapshot last_replication_success", last_replication, now_ts),
            "operator", "reconcile encrypted replication and recovery point writer",
            {"type": "top", "field": "last_replication_success"}, last_replication,
        )
    return reasons


def _timestamp_at_locator(snapshot: dict | None, locator: dict) -> int:
    if not isinstance(snapshot, dict):
        return 0
    kind = locator.get("type")
    if kind == "top":
        return _status_ts(snapshot.get(locator.get("field")))
    contexts = snapshot.get("contexts", [])
    if not isinstance(contexts, list):
        return 0
    target_id = str(locator.get("id") or "")
    for context in contexts:
        if not isinstance(context, dict) or str(context.get("id") or "") != target_id:
            continue
        if kind == "context":
            return _status_ts(context.get(locator.get("field")))
        if kind == "target":
            target = context.get("target")
            if isinstance(target, dict):
                fields = locator.get("fields")
                if isinstance(fields, list) and fields:
                    return max(_status_ts(target.get(field)) for field in fields)
                return _status_ts(target.get(locator.get("field")))
    return 0


def recovery_timestamps_advanced(
    previous_reasons: list[dict],
    old_snapshot: dict | None,
    new_snapshot: dict | None,
) -> bool:
    if not isinstance(new_snapshot, dict):
        return False
    for reason in previous_reasons:
        locator = reason.get("locator")
        if not isinstance(locator, dict):
            continue
        old_value = int(reason.get("old_value") or 0)
        if old_snapshot is not None:
            old_observed = _timestamp_at_locator(old_snapshot, locator)
            if old_observed > old_value:
                old_value = old_observed
        new_value = _timestamp_at_locator(new_snapshot, locator)
        if new_value <= old_value:
            return False
    return True


def load_status_recovery_steps(environment: dict[str, str]) -> list[dict]:
    max_steps = status_thresholds(environment)["recovery_max_steps"]
    path_text = environment.get("MAIL_LANE_STATUS_RECOVERY_FILE", "").strip()
    raw_steps: object = []
    if path_text:
        try:
            path = Path(path_text)
            if path.is_file():
                data = json.loads(path.read_text(encoding="utf-8"))
                raw_steps = data.get("steps", []) if isinstance(data, dict) else data
        except (OSError, json.JSONDecodeError):
            raw_steps = []
    if not isinstance(raw_steps, list):
        return []
    steps: list[dict] = []
    for item in raw_steps:
        if not isinstance(item, dict):
            continue
        command = item.get("command")
        if isinstance(command, str):
            try:
                command = shlex.split(command)
            except ValueError:
                continue
        if not isinstance(command, list) or not command:
            continue
        try:
            timeout = max(1.0, min(float(item.get("timeout", 30)), 300.0))
        except (TypeError, ValueError):
            timeout = 30.0
        steps.append(
            {
                "id": sanitize_text(item.get("id") or f"step-{len(steps) + 1}", 60),
                "category": sanitize_text(item.get("category") or "general", 60),
                "command": [str(part) for part in command],
                "timeout": timeout,
            }
        )
        if len(steps) >= max_steps:
            break
    return steps


def run_status_recovery(
    environment: dict[str, str], audit_file: Path, now: datetime
) -> list[dict]:
    results: list[dict] = []
    for step in load_status_recovery_steps(environment):
        ok = False
        returncode = -1
        detail = ""
        try:
            proc = subprocess.run(
                step["command"], text=True, capture_output=True,
                timeout=step["timeout"], env=environment,
            )
            returncode = proc.returncode
            ok = returncode == 0
            if not ok:
                detail = sanitize_text((proc.stderr or proc.stdout or "").strip(), 120)
        except Exception as exc:
            detail = sanitize_text(exc, 120)
        results.append(
            {
                "id": step["id"],
                "category": step["category"],
                "ok": ok,
                "returncode": returncode,
                "detail": detail,
            }
        )
        append_audit(
            audit_file,
            {
                "timestamp": iso(now),
                "event": "status_digest_recovery",
                "status": "ok" if ok else "failed",
                "step": step["id"],
                "category": step["category"],
                "returncode": returncode,
                **({"error": detail} if detail else {}),
            },
        )
    return results


def load_status_recipients(environment: dict[str, str]) -> list[dict]:
    by_address: dict[str, dict] = {}

    def merge(address: str, role: str, projects: list[str], contexts: list[str],
              explicit: bool) -> None:
        entry = by_address.get(address)
        if entry is None:
            entry = {
                "address": address,
                "role": role,
                "projects": set(),
                "contexts": set(),
                "explicit": explicit,
            }
            by_address[address] = entry
        if role == "operator":
            entry["role"] = "operator"
        entry["explicit"] = bool(entry["explicit"] or explicit)
        entry["projects"].update(projects)
        entry["contexts"].update(contexts)

    path_text = environment.get("MAIL_LANE_STATUS_RECIPIENTS_FILE", "").strip()
    if path_text:
        try:
            path = Path(path_text)
            if path.is_file():
                data = json.loads(path.read_text(encoding="utf-8"))
                items = data.get("recipients", []) if isinstance(data, dict) else data
                if isinstance(items, list):
                    for item in items:
                        if not isinstance(item, dict):
                            continue
                        address = str(item.get("address") or item.get("email") or "").strip()
                        if not EMAIL_RE.fullmatch(address):
                            continue
                        role = str(item.get("role") or "external").strip().lower()
                        if role == "operator":
                            merge(address, "operator", [], [], True)
                            continue
                        projects_raw = item.get("projects") or item.get("project_ids") or []
                        contexts_raw = item.get("contexts") or item.get("context_ids") or []
                        if isinstance(projects_raw, str):
                            projects_raw = [projects_raw]
                        if isinstance(contexts_raw, str):
                            contexts_raw = [contexts_raw]
                        projects = [str(value) for value in projects_raw if str(value).strip()]
                        context_ids = [str(value) for value in contexts_raw if str(value).strip()]
                        if not projects and not context_ids:
                            continue
                        merge(address, "external", projects, context_ids, True)
        except (OSError, json.JSONDecodeError):
            pass

    if not any(entry["role"] == "operator" for entry in by_address.values()):
        mailbox = parse_env_file(
            Path(environment.get("MAIL_LANE_MAILBOX_ENV", DEFAULT_MAILBOX_ENV))
        )
        catchall = mailbox.get("MAILBOX_CATCHALL", "").strip()
        domain = mailbox.get("MAILBOX_DOMAIN", "").strip()
        address = catchall if "@" in catchall else (
            f"{catchall}@{domain}" if catchall and domain else ""
        )
        if address and EMAIL_RE.fullmatch(address):
            merge(address, "operator", [], [], False)
    return list(by_address.values())


def contexts_for_recipient(recipient: dict, contexts: list[dict]) -> list[dict]:
    if recipient.get("role") == "operator":
        return list(contexts)
    projects = recipient.get("projects") or set()
    context_ids = recipient.get("contexts") or set()
    return [
        context for context in contexts
        if str(context.get("project_id") or "") in projects
        or str(context.get("id") or "") in context_ids
    ]


def _app_state(value: object) -> str:
    state = value.get("state") if isinstance(value, dict) else value
    return str(state or "").strip().upper()


def reconcile_context(
    context: dict, now_ts: int, thresholds: dict[str, int]
) -> dict:
    interlocks = context.get("interlocks") if isinstance(context.get("interlocks"), dict) else {}
    provision = str(context.get("provision_state") or "").strip().lower()
    target = context.get("target") if isinstance(context.get("target"), dict) else None
    target_active = _target_active(context)
    faults: list[dict] = []

    def add_fault(key: str, owner: str, action: str) -> None:
        if not any(item["key"] == key for item in faults):
            faults.append({"key": key, "owner": owner, "action": action})

    if target is None:
        if provision == "provisioned" and str(interlocks.get("target_active") or "").upper() == "OK":
            target_state = "OK"
            target_detail = "provider target provisioned"
        else:
            target_state = "N/A"
            target_detail = "no active target"
    else:
        heartbeat_ok = str(target.get("heartbeat_ok", "")).strip().lower() in {
            "1", "true", "yes", "on",
        }
        last_seen = _status_ts(target.get("last_seen_at"))
        last_heartbeat = _status_ts(target.get("last_heartbeat_at"))
        if not last_seen and not last_heartbeat:
            target_state = "N/A"
            target_detail = "no heartbeat yet"
        elif (
            heartbeat_ok
            and last_seen > 0
            and now_ts - last_seen <= thresholds["heartbeat"]
            and (last_heartbeat <= 0 or now_ts - last_heartbeat <= thresholds["heartbeat"])
        ):
            target_state = "OK"
            target_detail = "heartbeat online"
        else:
            target_state = "DEGRADED"
            target_detail = "heartbeat offline"
    if target_state == "DEGRADED":
        add_fault("target", "operator", "restore target heartbeat/overlay")

    guest_version = str(context.get("guest_version") or "").strip()
    guest_hint = str(context.get("guest_state") or "").strip().lower()
    if isinstance(context.get("guest"), dict):
        guest_hint = guest_hint or str(context["guest"].get("state") or "").strip().lower()
    if target is not None:
        guest_hint = guest_hint or str(target.get("guest_state") or "").strip().lower()
        if not guest_version:
            guest_version = str(target.get("guest_version") or "").strip()
    guest_fault = guest_hint in {"failed", "fail", "degraded", "error", "aborted"} or any(
        token in guest_version.lower()
        for token in ("failed", "degraded", "error", "aborted")
    )
    if _status_placeholder(guest_version):
        guest_state = "N/A"
    elif guest_fault:
        guest_state = "FAILED"
    else:
        guest_state = "OK"
    if guest_state == "FAILED":
        add_fault("guest", "operator", "repair or re-enroll the failed guest")

    release = context.get("release") if isinstance(context.get("release"), dict) else {}
    active = str(release.get("active") or context.get("app_version") or "").strip()
    running = str(release.get("running") or "").strip()
    staged = str(release.get("staged") or "").strip()
    release_hint = str(release.get("state") or "").strip().lower()
    app_version = str(context.get("app_version") or "").strip()
    release_fault = False
    release_state = "N/A"
    if release_hint in {"failed", "error", "aborted"}:
        release_fault = True
        release_state = "FAILED"
        add_fault("release_failed", "operator", "repair the failed release/config reconciliation")
    elif release_hint in {"degraded", "stale"}:
        release_fault = True
        release_state = "DEGRADED"
        add_fault("release_degraded", "operator", "reconcile the degraded release/config")
    if not _status_placeholder(running) and (
        _status_placeholder(active) or running != active
    ):
        release_fault = True
        release_state = "MISMATCH"
        add_fault(
            "release_mismatch" if not _status_placeholder(active) else "release_inconsistent",
            "operator", "reconcile running and active release versions",
        )
    if (
        not _status_placeholder(app_version)
        and not _status_placeholder(active)
        and app_version != active
    ):
        release_fault = True
        release_state = "MISMATCH"
        add_fault("release_inconsistent", "operator", "reconcile context and release versions")
    if not release_fault:
        release_state = "OK" if not _status_placeholder(active) else "N/A"

    replication = context.get("replication") if isinstance(context.get("replication"), dict) else {}
    rep_hint = str(replication.get("state") or "").strip().upper()
    rep_outcome = str(replication.get("outcome") or "never").strip().lower()
    if rep_hint in {"FAILED", "ERROR", "ABORTED"} or rep_outcome == "failed":
        rep_state = "FAILED"
        add_fault("replication_failed", "operator", "repair encrypted replication")
    elif rep_hint in {"DEGRADED", "STALE"}:
        rep_state = "DEGRADED"
        add_fault("replication_stale", "operator", "repair stale encrypted replication")
    elif rep_hint in {"", "N/A", "NA", "NONE", "NEVER"} and rep_outcome in {"", "never", "n/a", "na", "none"}:
        rep_state = "N/A"
    else:
        rep_state = "OK"

    apps_line_parts: list[str] = []
    app_faults: list[dict] = []
    apps = context.get("apps") if isinstance(context.get("apps"), dict) else {}
    ctx_probe = _status_ts(context.get("app_status_checked_at"))
    probe_stale = ctx_probe <= 0 or now_ts - ctx_probe > thresholds["probe"]
    if not apps:
        apps_line_parts.append("N/A")
    else:
        for key in sorted(apps):
            state = _app_state(apps[key])
            label = APP_LABELS.get(key, sanitize_text(key, 32))
            if state in {"", "N/A", "NA", "NONE", "DISABLED", "NOT_INSTALLED", "NOT INSTALLED"}:
                display = "N/A"
            elif state == "UNKNOWN":
                display = "PENDING" if ctx_probe <= 0 else ("STALE" if probe_stale else "PENDING")
            elif state in {"ABORTED", "FAILED", "FAIL", "ERROR"}:
                display = f"FAILED({state})"
                app_faults.append(
                    {
                        "key": f"app:{key}",
                        "owner": "client",
                        "action": f"repair application {label}",
                    }
                )
            else:
                display = state
            apps_line_parts.append(f"{label}={display}")
    for fault in app_faults:
        add_fault(fault["key"], fault["owner"], fault["action"])

    return {
        "target": {"state": target_state, "detail": target_detail},
        "guest": {
            "version": "N/A" if _status_placeholder(guest_version) else guest_version,
            "state": guest_state,
        },
        "release": {
            "active": active or "N/A",
            "running": running or "N/A",
            "staged": staged or "N/A",
            "state": release_state,
        },
        "replication": {"state": rep_state, "outcome": rep_outcome or "never"},
        "apps_display": ", ".join(apps_line_parts),
        "faults": faults,
        "target_active": target_active,
    }


def classify_context(
    context: dict, now_ts: int, thresholds: dict[str, int]
) -> dict:
    raw_interlocks = context.get("interlocks") if isinstance(context.get("interlocks"), dict) else {}
    target_active = _target_active(context)
    reconcile = reconcile_context(context, now_ts, thresholds)
    fault_entries: list[dict] = []
    expected_entries: list[dict] = []
    ordered_keys = [key for key in REQUIRED_INTERLOCKS if key in raw_interlocks]
    ordered_keys.extend(key for key in raw_interlocks if key not in ordered_keys)
    for key in ordered_keys:
        status = str(raw_interlocks.get(key) or "").strip().upper()
        if not status or status == "OK":
            continue
        owner, action = INTERLOCK_META.get(key, ("operator", "review blocked interlock"))
        is_fault = (
            status in {"FAILED", "ERROR", "ABORTED"}
            or (key == "dependencies_healthy" and status == "BLOCKED")
            or (key == "overlay_reachable" and status == "BLOCKED" and target_active)
        )
        entry = {
            "key": key,
            "status": status,
            "owner": owner,
            "action": action,
            "fault": is_fault,
            "marker": "FAILED" if is_fault else "PENDING",
        }
        if is_fault:
            fault_entries.append(entry)
        else:
            expected_entries.append(entry)

    faults: list[dict] = []
    for entry in fault_entries:
        faults.append({"key": entry["key"], "owner": entry["owner"], "action": entry["action"]})
    faults.extend(reconcile["faults"])
    alarms = context.get("alarms") if isinstance(context.get("alarms"), list) else []
    active_alarms = []
    for alarm in alarms:
        if not isinstance(alarm, dict):
            continue
        if "active" in alarm and not bool(alarm.get("active")):
            continue
        state = str(alarm.get("state") or "").strip().upper()
        if state in {"DSUPR", "SHLVD", "OOSRV"}:
            continue
        active_alarms.append(alarm)

    high_alarm = any(
        str(alarm.get("priority") or "").strip().lower() in {"high", "critical"}
        for alarm in active_alarms
    )
    if faults:
        status = "FAILED"
        summary = "faults: " + ", ".join(item["key"] for item in faults)
    elif expected_entries:
        status = "BLOCKED"
        summary = "onboarding/config suspension: " + ", ".join(
            item["key"] for item in expected_entries
        )
    elif high_alarm:
        status = "FAILED"
        summary = f"{len(active_alarms)} open high/critical interruption(s)"
    elif active_alarms:
        status = "ATTENTION"
        summary = f"{len(active_alarms)} alarm(s)"
    else:
        status = "OK"
        summary = "all required interlocks OK"

    blocked_entries = fault_entries + expected_entries
    next_actions: list[tuple[str, str]] = []
    for entry in blocked_entries + ([{"owner": f["owner"], "action": f["action"]} for f in faults]):
        pair = (entry["owner"], entry["action"])
        if pair not in next_actions:
            next_actions.append(pair)
    return {
        "status": status,
        "summary": summary,
        "fault_entries": fault_entries,
        "expected_entries": expected_entries,
        "blocked_entries": blocked_entries,
        "reconcile": reconcile,
        "active_alarms": active_alarms,
        "next_actions": next_actions,
    }


def render_context_section(
    context: dict, now: datetime, thresholds: dict[str, int]
) -> str:
    now_ts = int(now.timestamp())
    classified = classify_context(context, now_ts, thresholds)
    reconcile = classified["reconcile"]
    context_id = str(context.get("id") or "").strip()
    name = str(context.get("name") or context_id or "unknown")
    stored_runtime = str(context.get("runtime_state") or "UNKNOWN").strip().upper()
    blocked_keys = [entry["key"] for entry in classified["blocked_entries"]]
    if blocked_keys and stored_runtime in {"EXECUTE", "STARTING"}:
        runtime = "SUSPENDED"
    elif blocked_keys and stored_runtime in {"STOPPED", "UNKNOWN"}:
        runtime = "IDLE"
    else:
        runtime = stored_runtime or "UNKNOWN"
    if classified["blocked_entries"]:
        blocked_line = "; ".join(
            f"{entry['key']}={entry['status']}/{entry['marker']} "
            f"(owner={entry['owner']}: {entry['action']})"
            for entry in classified["blocked_entries"]
        )
    else:
        blocked_line = "none"
    if classified["next_actions"]:
        next_line = ", ".join(
            f"{owner}: {action}" for owner, action in classified["next_actions"]
        )
    else:
        next_line = "none"
    alarm_count = len(classified["active_alarms"])
    alarm_tags = ", ".join(
        sanitize_text(alarm.get("tag") or "alarm", 32)
        for alarm in classified["active_alarms"]
    )
    alarms_line = f"{alarm_count}" + (f" ({alarm_tags})" if alarm_tags else "")
    if classified["status"] == "BLOCKED":
        alarms_line = f"{alarm_count}"
    probe_ts = _status_ts(context.get("app_status_checked_at"))
    probe_text = (
        datetime.fromtimestamp(probe_ts, tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
        if probe_ts > 0 else "N/A"
    )
    guest_version = sanitize_text(reconcile["guest"]["version"], 80)
    release = reconcile["release"]
    lines = [
        f"## {sanitize_text(name, 120)} ({sanitize_text(context_id, 64)})",
        f"- Project: {sanitize_text(context.get('project_id') or 'N/A', 80)}",
        f"- Overall status: {classified['status']} — {classified['summary']}",
        f"- Context PackML: {runtime} (blocked permissives: {', '.join(blocked_keys) or 'none'})",
        f"- Applications: {reconcile['apps_display']}",
        f"- Blocked permissives: {blocked_line}",
        f"- Required next actions: {next_line}",
        f"- Last health/probe: {probe_text}",
        f"- Target: {reconcile['target']['state']} — {reconcile['target']['detail']}",
        f"- Guest: {guest_version} ({reconcile['guest']['state']})",
        f"- Release/source: active={sanitize_text(release['active'], 80)}, "
        f"running={sanitize_text(release['running'], 80)}, "
        f"staged={sanitize_text(release['staged'], 80)} ({release['state']})",
        f"- Replication: {reconcile['replication']['state']} — "
        f"outcome={sanitize_text(reconcile['replication']['outcome'], 40)}",
        f"- Open interruptions: {alarms_line}",
    ]
    return "\n".join(lines)


def send_status_stale_alert(
    environment: dict[str, str],
    environment_label: str,
    stale_reasons: list[dict],
    recovery_results: list[dict],
    now: datetime,
) -> tuple[bool, str]:
    context_label = sanitize_text(environment.get("MAIL_LANE_CONTEXT", "status-digest"), 60)
    lines = [
        f"Status digest stale-monitoring escalation on {context_label} "
        f"(environment={environment_label}).",
        "",
        f"time: {iso(now)}",
        f"stale_reasons: {len(stale_reasons)}",
        "",
    ]
    if recovery_results:
        lines.append("Recovery attempted:")
        for result in recovery_results:
            status = "ok" if result["ok"] else f"failed rc={result['returncode']}"
            detail = f" {result['detail']}" if result.get("detail") else ""
            lines.append(
                f"- {result['id']} ({result['category']}): {status}{detail}"
            )
    else:
        lines.append("Recovery attempted: none configured")
    lines.extend(["", "Unresolved stale reasons (owner/action required):"])
    for reason in stale_reasons:
        lines.append(
            f"- {reason['key']}: {reason['detail']} "
            f"(owner={reason['owner']}, action={reason['action']})"
        )
    lines.extend(
        [
            "",
            "Required action (owner): "
            + ", ".join(
                f"{reason['owner']}: {reason['action']}" for reason in stale_reasons
            ),
            "No secret values, addresses, private URLs or payloads are included in this alert.",
        ]
    )
    subject = (
        f"[{context_label}][STATUS-DIGEST][{environment_label}][STALE] "
        f"{len(stale_reasons)} stale pipeline reason(s)"
    )
    return send_lane_alert(
        environment,
        kind="status-digest-stale",
        subject=subject,
        body="\n".join(lines),
        task_id="status-digest",
        priority="P000",
        include_infra=False,
    )


def send_status_digest_mail(
    environment: dict[str, str],
    recipient: dict,
    subject: str,
    body: str,
) -> tuple[bool, str]:
    if recipient.get("explicit") or recipient.get("role") != "operator":
        fd, temp_path = tempfile.mkstemp(prefix="mail-lane-recipient-", suffix=".txt")
        try:
            os.chmod(temp_path, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(recipient["address"] + "\n")
            return send_lane_alert(
                environment,
                kind="status-digest",
                subject=subject,
                body=body,
                task_id="status-digest",
                priority="P200",
                include_infra=False,
                recipient_file=temp_path,
            )
        finally:
            try:
                os.unlink(temp_path)
            except OSError:
                pass
    return send_lane_alert(
        environment,
        kind="status-digest",
        subject=subject,
        body=body,
        task_id="status-digest",
        priority="P200",
        include_infra=False,
    )


def _missing_snapshot_reason(error: str) -> dict:
    return {
        "key": "snapshot:missing",
        "kind": "snapshot_missing",
        "detail": sanitize_text(error or "snapshot is missing/unreadable", 180),
        "owner": "operator",
        "action": "restore admin-app snapshot writer and admin control plane",
        "locator": {"type": "top", "field": "generated_at"},
        "old_value": 0,
    }


def _state_key(environment_label: str, reason: dict) -> str:
    return f"{environment_label}|{reason['key']}"


def _record_deferred_digest(
    environment: dict[str, str],
    state_path: Path,
    context: dict,
    *,
    now: datetime,
    environment_label: str,
    recipient: dict,
    subject: str,
    body: str,
    error: str,
) -> None:
    """Persist a digest that could not be delivered so it is never silently dropped."""
    safe_body = sanitize_text(body, 8000)
    safe_subject = sanitize_text(subject, 200)
    timestamp = now.astimezone(timezone.utc).strftime("%Y-%m-%dT%H%M%SZ")
    record = {
        "timestamp": iso(now),
        "status": "deferred",
        "environment": environment_label,
        "role": recipient.get("role", "external"),
        "address_hash": hashlib.sha256(
            str(recipient.get("address", "")).encode("utf-8")
        ).hexdigest()[:16],
        "subject": safe_subject,
        "body": safe_body,
        "error": sanitize_text(error, 200),
    }
    context.setdefault("deferred_digests", []).append(record)
    # A file write failure is a real failure: surface it and keep the pending
    # record in state so the next run retries instead of dropping the digest.
    try:
        deferred_dir = state_path.parent / "status-digest-deferred"
        deferred_dir.mkdir(parents=True, exist_ok=True)
        target = deferred_dir / f"{timestamp}-{record['address_hash']}.json"
        save_json_atomic(target, record)
    except OSError as exc:
        print(
            f"mail-lane status digest deferred record failed: {sanitize_text(str(exc))}",
            file=sys.stderr,
        )
        raise


def _emit_status_digests(
    environment: dict[str, str],
    contexts: list[dict],
    state_path: Path,
    stale_context: dict,
    *,
    now: datetime,
    environment_label: str,
    thresholds: dict[str, int],
    digest_due: bool,
    digests: dict,
    audit_file: Path,
    stale_suffix: str,
    deferred_records: list[dict],
) -> tuple[int, bool, int]:
    """Send the per-recipient/per-context scoped digest; return (sent, errors, skipped_empty)."""
    digest_errors = False
    digest_sent = 0
    digest_skipped_empty = 0
    if not digest_due:
        return digest_sent, digest_errors, digest_skipped_empty
    recipients = load_status_recipients(environment)
    if contexts and not recipients:
        digest_errors = True
        append_audit(
            audit_file,
            {
                "timestamp": iso(now),
                "event": "status_digest_digest",
                "status": "failed",
                "environment": environment_label,
                "role": "none",
                "error": "no runtime recipients configured",
            },
        )
    digest_date = now.astimezone(timezone.utc).strftime("%Y-%m-%d")
    for recipient in recipients:
        selected = contexts_for_recipient(recipient, contexts)
        if not selected:
            digest_skipped_empty += 1
            append_audit(
                audit_file,
                {
                    "timestamp": iso(now),
                    "event": "status_digest_digest",
                    "status": "skipped-empty",
                    "environment": environment_label,
                    "role": recipient["role"],
                    "date": digest_date,
                },
            )
            continue
        address_hash = hashlib.sha256(
            recipient["address"].encode("utf-8")
        ).hexdigest()[:16]
        digest_key = (
            f"{environment_label}|{digest_date}|{recipient['role']}|{address_hash}"
        )
        prior = digests.get(digest_key)
        if isinstance(prior, dict) and prior.get("status") in {"sent", "deferred"}:
            continue
        sections = [
            render_context_section(context, now, thresholds) for context in selected
        ]
        severity_line = ""
        if stale_suffix:
            severity_line = (
                f"[STALE] Monitoring pipeline stale while digest sent: {stale_suffix}\n\n"
            )
        body = (
            f"Daily status digest {digest_date} — environment: {environment_label}\n\n"
            + severity_line
            + "\n\n".join(sections)
            + "\n\nNo secret values, credentials, addresses, private URLs or test payloads "
            "are included in this digest.\n"
        )
        prefix = f"[STALE]" if stale_suffix else ""
        subject = (
            f"{prefix}[STATUS][{environment_label}] {digest_date} — "
            f"{len(selected)} context(s)"
        )
        ok, note = send_status_digest_mail(environment, recipient, subject, body)
        if ok:
            digest_sent += 1
            digests[digest_key] = {
                "status": "sent",
                "sent_at": iso(now),
                "context_count": len(selected),
                "stale": bool(stale_suffix),
            }
            append_audit(
                audit_file,
                {
                    "timestamp": iso(now),
                    "event": "status_digest_digest",
                    "status": "sent",
                    "environment": environment_label,
                    "role": recipient["role"],
                    "date": digest_date,
                    "context_count": len(selected),
                    "stale": bool(stale_suffix),
                },
            )
        else:
            digest_errors = True
            digests[digest_key] = {
                "status": "failed",
                "attempted_at": iso(now),
                "context_count": len(selected),
                "stale": bool(stale_suffix),
            }
            _record_deferred_digest(
                environment,
                state_path,
                stale_context,
                now=now,
                environment_label=environment_label,
                recipient=recipient,
                subject=subject,
                body=body,
                error=note,
            )
            deferred_records.append(
                {
                    "role": recipient["role"],
                    "date": digest_date,
                    "address_hash": address_hash,
                    "error": sanitize_text(note, 200),
                }
            )
            append_audit(
                audit_file,
                {
                    "timestamp": iso(now),
                    "event": "status_digest_digest",
                    "status": "deferred",
                    "environment": environment_label,
                    "role": recipient["role"],
                    "date": digest_date,
                    "context_count": len(selected),
                    "stale": bool(stale_suffix),
                    "error": sanitize_text(note),
                },
            )
            print(
                f"mail-lane status digest delivery deferred: {sanitize_text(note)}",
                file=sys.stderr,
            )
    return digest_sent, digest_errors, digest_skipped_empty


def _alert_deferred_digests(
    environment: dict[str, str],
    environment_label: str,
    deferred_records: list[dict],
    now: datetime,
) -> bool:
    context_label = sanitize_text(environment.get("MAIL_LANE_CONTEXT", "status-digest"), 60)
    lines = [
        f"Status digest deferred on {context_label} (environment={environment_label}).",
        "",
        f"time: {iso(now)}",
        f"deferred_count: {len(deferred_records)}",
        "",
        "Delivery was impossible; each digest is persisted under "
        "status-digest-deferred/ in the status-digest state directory and will be "
        "retried on the next run.",
        "",
    ]
    for record in deferred_records:
        lines.append(
            f"- role={record['role']} date={record['date']} "
            f"address_hash={record['address_hash']} error={record['error']}"
        )
    lines.append(
        "No secret values, addresses, private URLs or payloads are included in this alert."
    )
    subject = (
        f"[{context_label}][STATUS-DIGEST][{environment_label}][DEFERRED] "
        f"{len(deferred_records)} digest(s) deferred"
    )
    return send_lane_alert(
        environment,
        kind="status-digest-deferred",
        subject=subject,
        body="\n".join(lines),
        task_id="status-digest",
        priority="P000",
        include_infra=False,
    )[0]


def status_digest(
    environment: dict[str, str],
    *,
    now: datetime | None = None,
) -> int:
    now = now or now_utc()
    now_ts = int(now.timestamp())
    audit_file = audit_file_from_env(environment)
    state_path = state_dir_from_env(environment) / "status-digest-state.json"
    thresholds = status_thresholds(environment)
    loaded = load_json(state_path, {})
    if not isinstance(loaded, dict):
        loaded = {}
    stale_alerts = loaded.get("stale_alerts")
    if not isinstance(stale_alerts, dict):
        stale_alerts = {}
    digests = loaded.get("digests")
    if not isinstance(digests, dict):
        digests = {}

    snapshot, fetch_error = fetch_status_snapshot(environment)
    recovery_results: list[dict] = []
    recovered = False
    stale_reasons: list[dict] = []
    environment_label = snapshot_environment(snapshot, environment)

    if snapshot is None:
        initial_reason = _missing_snapshot_reason(fetch_error)
        recovery_results = run_status_recovery(environment, audit_file, now)
        refreshed, refreshed_error = fetch_status_snapshot(environment)
        if refreshed is not None:
            new_stale = evaluate_stale_reasons(refreshed, now_ts, thresholds)
            if not new_stale and recovery_timestamps_advanced([initial_reason], None, refreshed):
                snapshot = refreshed
                stale_reasons = []
                recovered = True
            else:
                snapshot = refreshed
                stale_reasons = new_stale or [initial_reason]
                if not new_stale:
                    initial_reason = dict(initial_reason)
                    initial_reason["detail"] = "recovery did not refresh snapshot timestamps"
                    stale_reasons = [initial_reason]
        else:
            stale_reasons = [_missing_snapshot_reason(refreshed_error or fetch_error)]
        environment_label = snapshot_environment(snapshot, environment)
    else:
        stale_reasons = evaluate_stale_reasons(snapshot, now_ts, thresholds)
        if stale_reasons:
            old_snapshot = snapshot
            recovery_results = run_status_recovery(environment, audit_file, now)
            refreshed, refreshed_error = fetch_status_snapshot(environment)
            if refreshed is not None:
                new_stale = evaluate_stale_reasons(refreshed, now_ts, thresholds)
                if not new_stale and recovery_timestamps_advanced(
                    stale_reasons, old_snapshot, refreshed
                ):
                    snapshot = refreshed
                    stale_reasons = []
                    recovered = True
                else:
                    snapshot = refreshed
                    if new_stale:
                        stale_reasons = new_stale
                    else:
                        stale_reasons = [
                            dict(reason, detail="recovery did not advance refreshed timestamps")
                            for reason in stale_reasons
                        ]
            else:
                snapshot = None
                stale_reasons = stale_reasons + [
                    _missing_snapshot_reason(refreshed_error or "snapshot refresh failed")
                ]
            environment_label = snapshot_environment(snapshot, environment)

    digest_due = now.hour >= int(environment.get("MAIL_LANE_STATUS_DIGEST_HOUR", "8"))
    digest_date = now.astimezone(timezone.utc).strftime("%Y-%m-%d")
    contexts = [
        context for context in (snapshot.get("contexts", []) if isinstance(snapshot, dict) else [])
        if isinstance(context, dict)
    ]
    stale_alert_failed = False
    if stale_reasons:
        prefix = environment_label + "|"
        remaining_keys = {_state_key(environment_label, reason) for reason in stale_reasons}
        for key in list(stale_alerts):
            if key.startswith(prefix) and key not in remaining_keys:
                del stale_alerts[key]
        cooldown = thresholds["alarm_cooldown"]
        due: list[dict] = []
        for reason in stale_reasons:
            key = _state_key(environment_label, reason)
            prior = stale_alerts.get(key)
            if not isinstance(prior, dict):
                prior = {}
            last_alert_ts = _status_ts(prior.get("last_alert_at_ts"))
            should_alert = last_alert_ts <= 0 or now_ts - last_alert_ts >= cooldown
            stale_alerts[key] = {
                "first_seen_at": prior.get("first_seen_at") or iso(now),
                "last_seen_at": iso(now),
                "last_alert_at": prior.get("last_alert_at") or "",
                "last_alert_at_ts": last_alert_ts,
                "detail": sanitize_text(reason["detail"], 160),
            }
            if should_alert:
                due.append(reason)
        alert_status = "suppressed"
        alert_detail = ""
        if due:
            ok, note = send_status_stale_alert(
                environment, environment_label, stale_reasons, recovery_results, now
            )
            if ok:
                alert_status = "sent"
                for reason in due:
                    key = _state_key(environment_label, reason)
                    stale_alerts[key]["last_alert_at"] = iso(now)
                    stale_alerts[key]["last_alert_at_ts"] = now_ts
            else:
                alert_status = "failed"
                stale_alert_failed = True
                alert_detail = note
                print(
                    f"mail-lane status digest stale alert failed: {sanitize_text(note)}",
                    file=sys.stderr,
                )
        append_audit(
            audit_file,
            {
                "timestamp": iso(now),
                "event": "status_digest_stale_alert",
                "status": alert_status,
                "environment": environment_label,
                "stale_keys": sorted(reason["key"] for reason in stale_reasons),
                "due_keys": sorted(reason["key"] for reason in due),
                "recovery_steps": len(recovery_results),
                **({"error": sanitize_text(alert_detail)} if alert_detail else {}),
            },
        )
        save_json_atomic(
            state_path,
            {
                "updated_at": iso(now),
                "stale_alerts": stale_alerts,
                "digests": digests,
            },
        )
        stale_suffix = "; ".join(
            sorted(f"{reason['key']}: {reason['owner']} -> {reason['action']}" for reason in stale_reasons)
        )
        stale_context: dict = {}
        deferred_records: list[dict] = []
        digest_sent, digest_errors, digest_skipped_empty = _emit_status_digests(
            environment,
            contexts,
            state_path,
            stale_context,
            now=now,
            environment_label=environment_label,
            thresholds=thresholds,
            digest_due=digest_due,
            digests=digests,
            audit_file=audit_file,
            stale_suffix=stale_suffix,
            deferred_records=deferred_records,
        )
        alert_deferred_failed = False
        if deferred_records:
            alert_deferred_failed = not _alert_deferred_digests(
                environment, environment_label, deferred_records, now
            )
            append_audit(
                audit_file,
                {
                    "timestamp": iso(now),
                    "event": "status_digest_deferred_alert",
                    "status": "failed" if alert_deferred_failed else "sent",
                    "environment": environment_label,
                    "deferred": len(deferred_records),
                },
            )
        save_json_atomic(
            state_path,
            {
                "updated_at": iso(now),
                "stale_alerts": stale_alerts,
                "digests": digests,
                **(
                    {"deferred_digests": stale_context["deferred_digests"]}
                    if stale_context.get("deferred_digests") else {}
                ),
            },
        )
        append_audit(
            audit_file,
            {
                "timestamp": iso(now),
                "event": "status_digest",
                "status": "stale-unresolved",
                "environment": environment_label,
                "stale_keys": sorted(reason["key"] for reason in stale_reasons),
                "recovery_steps": len(recovery_results),
                "contexts": len(contexts),
                "digest_sent": digest_sent,
                "digest_skipped_empty": digest_skipped_empty,
                "digest_deferred": len(deferred_records),
                "delivery_failed": digest_errors,
            },
        )
        # The digest was still emitted (or persisted as deferred + alerted); the
        # only hard failure is a genuinely failed delivery path.
        return 1 if (stale_alert_failed or digest_errors or alert_deferred_failed) else 0

    prefix = environment_label + "|"
    for key in list(stale_alerts):
        if key.startswith(prefix):
            del stale_alerts[key]

    fresh_context: dict = {}
    deferred_records = []
    digest_sent, digest_errors, digest_skipped_empty = _emit_status_digests(
        environment,
        contexts,
        state_path,
        fresh_context,
        now=now,
        environment_label=environment_label,
        thresholds=thresholds,
        digest_due=digest_due,
        digests=digests,
        audit_file=audit_file,
        stale_suffix="",
        deferred_records=deferred_records,
    )
    alert_deferred_failed = False
    if deferred_records:
        alert_deferred_failed = not _alert_deferred_digests(
            environment, environment_label, deferred_records, now
        )
        append_audit(
            audit_file,
            {
                "timestamp": iso(now),
                "event": "status_digest_deferred_alert",
                "status": "failed" if alert_deferred_failed else "sent",
                "environment": environment_label,
                "deferred": len(deferred_records),
            },
        )
    save_json_atomic(
        state_path,
        {
            "updated_at": iso(now),
            "stale_alerts": stale_alerts,
            "digests": digests,
            **(
                {"deferred_digests": fresh_context["deferred_digests"]}
                if fresh_context.get("deferred_digests") else {}
            ),
        },
    )
    append_audit(
        audit_file,
        {
            "timestamp": iso(now),
            "event": "status_digest",
            "status": "stale-recovered" if recovered else "ok",
            "environment": environment_label,
            "contexts": len(contexts),
            "recovery_steps": len(recovery_results),
            "digest_sent": digest_sent,
            "digest_skipped_empty": digest_skipped_empty,
            "digest_deferred": len(deferred_records),
            "delivery_failed": digest_errors,
        },
    )
    if recovered:
        print(
            f"mail-lane status digest: recovered stale monitoring "
            f"(environment={environment_label})"
        )
    elif digest_due:
        print(
            f"mail-lane status digest: ok (environment={environment_label}, "
            f"contexts={len(contexts)}, sent={digest_sent}, "
            f"omitted_empty={digest_skipped_empty})"
        )
    else:
        print(
            f"mail-lane status digest: ok (environment={environment_label}, "
            f"contexts={len(contexts)}, digest not due)"
        )
    # A sent digest never fails the run; deferred digests were persisted and
    # alerted, so only a failed deferred alert is a hard failure.
    return 1 if (digest_errors or alert_deferred_failed) else 0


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

        # --- status-digest contract: classification, rendering, stale detection,
        # missing/stale recovery, dedup reset/recurrence, scoped digests, no leakage.
        status_base = int(base_time.timestamp())
        status_thresholds_env = {
            "MAIL_LANE_WRITER_STALE_SECONDS": "300",
            "MAIL_LANE_PROBE_STALE_SECONDS": "1800",
            "MAIL_LANE_HEARTBEAT_STALE_SECONDS": "900",
            "MAIL_LANE_REPLICATION_STALE_SECONDS": "900",
            "MAIL_LANE_STATUS_ALARM_COOLDOWN_SECONDS": "1800",
            "MAIL_LANE_STATUS_DIGEST_HOUR": "8",
            "MAIL_LANE_STATUS_RECOVERY_MAX_STEPS": "8",
        }
        thresholds = status_thresholds(status_thresholds_env)

        def fresh_snapshot(now_dt, contexts, environment="prod"):
            now_i = int(now_dt.timestamp())
            return {
                "environment": environment,
                "generated_at": now_i,
                "last_probe_at": now_i - 10,
                "last_heartbeat_at": now_i - 10,
                "last_replication_success": now_i - 10,
                "contexts": contexts,
            }

        def onboarding_context(now_i):
            return {
                "id": "c" * 32,
                "name": "Onboarding Context",
                "project_id": "proj-onboard",
                "provision_state": "selfhosted",
                "runtime_state": "STOPPED",
                "interlocks": {
                    "scope_approved": "BLOCKED",
                    "intake_valid": "BLOCKED",
                    "data_unlocked": "BLOCKED",
                    "llm_ready": "BLOCKED",
                    "feature_enabled": "BLOCKED",
                    "dependencies_healthy": "OK",
                    "policy_ready": "BLOCKED",
                    "target_active": "BLOCKED",
                    "overlay_reachable": "BLOCKED",
                },
                "apps": {
                    "artex": {"state": "UNKNOWN"},
                    "openwebui": {"state": "UNKNOWN"},
                    "pentagi": {"state": "UNKNOWN"},
                },
                "target": None,
                "guest_version": "unassigned",
                "app_version": "unassigned",
                "release": {"active": "N/A", "running": "N/A", "staged": "N/A", "state": "N/A"},
                "replication": {"state": "N/A", "outcome": "never"},
                "app_status_checked_at": 0,
                "alarms": [],
            }

        def healthy_context(now_i, context_id="a" * 32, project_id="projA", name="Healthy Context"):
            return {
                "id": context_id,
                "name": name,
                "project_id": project_id,
                "provision_state": "selfhosted",
                "runtime_state": "EXECUTE",
                "interlocks": {key: "OK" for key in REQUIRED_INTERLOCKS},
                "apps": {
                    "artex": {"state": "EXECUTE"},
                    "openwebui": {"state": "EXECUTE"},
                    "pentagi": {"state": "EXECUTE"},
                },
                "target": {
                    "cert_id": "cert1",
                    "heartbeat_ok": 1,
                    "last_seen_at": now_i - 10,
                    "last_heartbeat_at": now_i - 10,
                },
                "guest_version": "nixos-26.11",
                "app_version": "rel1",
                "release": {"active": "rel1", "running": "rel1", "staged": "", "state": "OK"},
                "replication": {"state": "OK", "outcome": "ok"},
                "app_status_checked_at": now_i - 10,
                "alarms": [],
            }

        # Expected authorization/config suspension is BLOCKED/onboarding, never a fault.
        onboarding = onboarding_context(status_base)
        onboarding_class = classify_context(onboarding, status_base, thresholds)
        assert onboarding_class["status"] == "BLOCKED", onboarding_class["status"]
        assert "onboarding" in onboarding_class["summary"], onboarding_class["summary"]
        onboarding_section = render_context_section(onboarding, base_time, thresholds)
        for forbidden in ("FAILED", "high", "critical", "UNKNOWN"):
            assert forbidden not in onboarding_section, f"blocked onboarding rendered {forbidden}"
        assert "scope_approved=BLOCKED/PENDING" in onboarding_section, onboarding_section
        assert "owner=operator" in onboarding_section, onboarding_section
        assert "ARTEX=PENDING" in onboarding_section, onboarding_section
        assert "Target: N/A" in onboarding_section and "Guest: N/A" in onboarding_section
        assert "Release/source:" in onboarding_section and "(N/A)" in onboarding_section
        assert "Replication: N/A" in onboarding_section

        # Real faults remain FAILED and reconcile target/guest/release/replication.
        fault_ctx = healthy_context(status_base)
        fault_ctx["interlocks"]["dependencies_healthy"] = "BLOCKED"
        fault_ctx["interlocks"]["overlay_reachable"] = "BLOCKED"
        fault_ctx["target"] = {
            "cert_id": "cert1", "heartbeat_ok": 0,
            "last_seen_at": status_base - 10, "last_heartbeat_at": status_base - 10,
        }
        fault_ctx["apps"]["artex"] = {"state": "ABORTED"}
        fault_ctx["guest_version"] = "failed"
        fault_ctx["release"] = {"active": "rel1", "running": "rel2", "staged": "", "state": "OK"}
        fault_ctx["replication"] = {"state": "DEGRADED", "outcome": "ok"}
        fault_class = classify_context(fault_ctx, status_base, thresholds)
        fault_keys = {item["key"] for item in fault_class["reconcile"]["faults"]}
        assert fault_class["status"] == "FAILED", fault_class["status"]
        assert "dependencies_healthy" in fault_class["summary"], fault_class["summary"]
        assert "overlay_reachable" in fault_class["summary"], fault_class["summary"]
        assert "release_mismatch" in fault_keys, fault_keys
        assert "guest" in fault_keys, fault_keys
        assert "replication_stale" in fault_keys, fault_keys
        assert "app:artex" in fault_keys, fault_keys
        fault_section = render_context_section(fault_ctx, base_time, thresholds)
        assert "FAILED" in fault_section and "dependencies_healthy=BLOCKED/FAILED" in fault_section
        assert "owner=client" in fault_section and "Required next actions:" in fault_section
        assert "release_mismatch" in fault_section and "Guest: failed (FAILED)" in fault_section

        failed_release = healthy_context(status_base)
        failed_release["release"]["state"] = "FAILED"
        failed_release_class = classify_context(failed_release, status_base, thresholds)
        assert failed_release_class["status"] == "FAILED"
        assert any(f["key"] == "release_failed" for f in failed_release_class["reconcile"]["faults"])

        # N/A vs missing/UNKNOWN vs real fault are distinct.
        na_ctx = healthy_context(status_base)
        na_ctx["apps"] = {
            "artex": {"state": "N/A"},
            "openwebui": {"state": "UNKNOWN"},
            "pentagi": {"state": "STOPPED"},
        }
        na_class = classify_context(na_ctx, status_base, thresholds)
        assert na_class["status"] == "OK", na_class["status"]
        na_section = render_context_section(na_ctx, base_time, thresholds)
        assert "ARTEX=N/A" in na_section and "Open WebUI=PENDING" in na_section
        assert "UNKNOWN" not in na_section and "FAILED" not in na_section
        stale_probe_ctx = copy.deepcopy(na_ctx)
        stale_probe_ctx["app_status_checked_at"] = status_base - 2000
        stale_probe_section = render_context_section(stale_probe_ctx, base_time, thresholds)
        assert "Open WebUI=STALE" in stale_probe_section, stale_probe_section

        # Stale detection uses configured thresholds and nonzero aging timestamps.
        healthy_ctx = healthy_context(status_base)
        fresh = fresh_snapshot(base_time, [healthy_ctx])
        assert evaluate_stale_reasons(fresh, status_base, thresholds) == []
        aged = copy.deepcopy(fresh)
        aged["generated_at"] = status_base - 301
        aged["last_probe_at"] = status_base - 1801
        aged["last_heartbeat_at"] = status_base - 901
        aged["last_replication_success"] = status_base - 901
        aged["contexts"][0]["app_status_checked_at"] = status_base - 1801
        aged["contexts"][0]["target"]["last_seen_at"] = status_base - 901
        aged["contexts"][0]["target"]["last_heartbeat_at"] = status_base - 901
        aged_keys = {reason["key"] for reason in evaluate_stale_reasons(aged, status_base, thresholds)}
        for expected_key in (
            "snapshot:writer", "snapshot:probe", f"context:{'a' * 32}:probe",
            "snapshot:heartbeat", f"context:{'a' * 32}:heartbeat", "snapshot:replication",
        ):
            assert expected_key in aged_keys, (expected_key, aged_keys)
        zeroed = copy.deepcopy(fresh)
        zeroed["last_probe_at"] = 0
        zeroed["last_heartbeat_at"] = 0
        zeroed["last_replication_success"] = 0
        zeroed["contexts"][0]["app_status_checked_at"] = 0
        zeroed["contexts"][0]["target"]["last_seen_at"] = 0
        zeroed["contexts"][0]["target"]["last_heartbeat_at"] = 0
        zero_keys = {reason["key"] for reason in evaluate_stale_reasons(zeroed, status_base, thresholds)}
        assert "snapshot:probe" in zero_keys and "snapshot:heartbeat" in zero_keys
        assert "snapshot:replication" in zero_keys and f"context:{'a' * 32}:probe" in zero_keys
        onboarding_zero = fresh_snapshot(base_time, [onboarding_context(status_base)])
        onboarding_zero["last_probe_at"] = 0
        onboarding_zero["last_heartbeat_at"] = 0
        onboarding_zero["last_replication_success"] = 0
        assert evaluate_stale_reasons(onboarding_zero, status_base, thresholds) == []

        status_env_base = dict(env)
        status_env_base.update(status_thresholds_env)
        status_env_base.update(
            {
                "MAIL_LANE_ENVIRONMENT": "prod",
                "MAIL_LANE_CONTEXT": "s-k3s-sigma-prod",
                "MAIL_LANE_MAILBOX_ENV": str(operator_mailbox_env),
                "MAIL_LANE_ALERT_CMD": f"{shlex.quote(sys.executable)} {shlex.quote(str(secret_alert))}",
                "SECRET_ALERT_ACCOUNT_ENV": str(account_env),
                "SECRET_ALERT_MAILBOX_ENV": str(mailbox_env),
                "SECRET_ALERT_OPERATOR_MAILBOX_ENV": str(operator_mailbox_env),
                "SECRET_ALERT_OPERATOR_FILE": str(work / "absent-operator"),
                "SECRET_ALERT_TO": "",
                "SECRET_ALERT_OPERATOR_EMAIL": "",
                "SECRET_ALERT_SMTP_URL": "",
            }
        )

        def recipient_file_for(name, recipients):
            path = work / f"status-recipients-{name}.json"
            path.write_text(json.dumps({"recipients": recipients}), encoding="utf-8")
            return path

        def scoped_env(name, snapshot_path, recovery_path, recipients_path=None):
            state = work / f"status-state-{name}"
            state.mkdir(parents=True, exist_ok=True)
            out = dict(status_env_base)
            out.update(
                {
                    "MAIL_LANE_STATE_DIR": str(state),
                    "MAIL_LANE_STATUS_SNAPSHOT_CMD": f"cat {shlex.quote(str(snapshot_path))}",
                    "MAIL_LANE_STATUS_RECOVERY_FILE": str(recovery_path),
                    "MAIL_LANE_STATUS_RECIPIENTS_FILE": str(recipients_path or default_recipients),
                }
            )
            return out, state

        default_recipients = recipient_file_for(
            "operator", [{"role": "operator", "address": "operator@selftest.localhost"}]
        )

        def mails_to(address):
            return [
                item for item in received
                if any(address in rcpt for rcpt in item.get("rcpt_to", []))
            ]

        def parsed_mail(item):
            message = email.parser.Parser(policy=email.policy.default).parsestr(
                item["data"]
            )
            subject = str(message.get("Subject", ""))
            try:
                body = str(message.get_content())
            except Exception:
                body = str(message.get_payload(decode=True) or b"")
            return subject, body

        def write_recovery(path, steps):
            payload = []
            for step_id, category, command in steps:
                payload.append(
                    {
                        "id": step_id,
                        "category": category,
                        "command": command,
                        "timeout": 20,
                    }
                )
            path.write_text(json.dumps({"steps": payload}), encoding="utf-8")

        def counter_step(counter_path, category, copy_path=None, snapshot_dest=None):
            cmd = f"printf '%s\n' {shlex.quote(category)} >> {shlex.quote(str(counter_path))}"
            if copy_path is not None and snapshot_dest is not None:
                cmd += (
                    f" && cp {shlex.quote(str(copy_path))} "
                    f"{shlex.quote(str(snapshot_dest))}"
                )
            return ["sh", "-c", cmd]

        # Missing snapshot: attempts bounded recovery across all configured paths,
        # escalates immediately when unresolved, dedups within cooldown, re-alerts after.
        missing_snapshot = work / "status-missing-snapshot.json"
        missing_counter = work / "status-missing-counter.txt"
        missing_recovery = work / "status-missing-recovery.json"
        write_recovery(
            missing_recovery,
            [
                ("control-plane-admin-app", "control-plane", counter_step(missing_counter, "control-plane")),
                ("probe-reconcile", "probe", counter_step(missing_counter, "probe")),
                ("heartbeat-guest-agent", "heartbeat", counter_step(missing_counter, "heartbeat")),
            ],
        )
        missing_env, missing_state = scoped_env("missing", missing_snapshot, missing_recovery)
        before = len(received)
        rc = status_digest(missing_env, now=base_time)
        assert rc == 0, "stale path must not hard-fail digest generation"
        call_lines = missing_counter.read_text(encoding="utf-8").splitlines()
        assert set(call_lines) == {"control-plane", "probe", "heartbeat"}, call_lines
        assert not missing_snapshot.exists()
        missing_new = [
            parsed_mail(item) for item in received[before:]
            if any("operator@selftest.localhost" in rcpt for rcpt in item["rcpt_to"])
        ]
        assert len(missing_new) == 1, "missing snapshot sent no escalation alarm"
        missing_subject, missing_mail = missing_new[0]
        assert "[STALE]" in missing_subject and "snapshot:missing" in missing_mail
        assert "owner=operator" in missing_mail and "Recovery attempted:" in missing_mail
        assert "control-plane" in missing_mail and "heartbeat" in missing_mail
        missing_audit = (missing_state / "mail-lane.jsonl").read_text(encoding="utf-8")
        assert "status_digest_recovery" in missing_audit
        # The alert is immediate and visible; the daily digest is emitted in the
        # same run even while stale (status_digest must not return a hard failure
        # that skips digest generation).
        missing_state_data = json.loads(
            (missing_state / "status-digest-state.json").read_text(encoding="utf-8")
        )
        assert isinstance(missing_state_data.get("digests"), dict)
        before = len(received)
        rc = status_digest(missing_env, now=base_time + timedelta(minutes=5))
        assert rc == 0
        assert len(received) == before, "ongoing stale incident ignored cooldown"
        rc = status_digest(missing_env, now=base_time + timedelta(minutes=31))
        assert rc == 0
        assert len(received) == before + 1, "ongoing stale incident did not re-alert after cooldown"

        # Missing snapshot recovery succeeds only after re-read and fresh timestamps,
        # and preserves a real FAILED context from the refreshed snapshot.
        recovered_snapshot = work / "status-recovered-missing.json"
        missing_new_ctx = healthy_context(status_base)
        missing_new_ctx["interlocks"]["dependencies_healthy"] = "BLOCKED"
        recovered_snapshot.write_text(
            json.dumps(fresh_snapshot(base_time, [missing_new_ctx])), encoding="utf-8"
        )
        missing_success_counter = work / "status-missing-success-counter.txt"
        missing_success_recovery = work / "status-missing-success-recovery.json"
        write_recovery(
            missing_success_recovery,
            [
                ("control-plane-admin-app", "control-plane", counter_step(missing_success_counter, "control-plane", recovered_snapshot, missing_snapshot)),
                ("probe-reconcile", "probe", counter_step(missing_success_counter, "probe", recovered_snapshot, missing_snapshot)),
                ("heartbeat-guest-agent", "heartbeat", counter_step(missing_success_counter, "heartbeat", recovered_snapshot, missing_snapshot)),
            ],
        )
        success_env, success_state = scoped_env(
            "missing-success", missing_snapshot, missing_success_recovery
        )
        missing_snapshot.unlink(missing_ok=True)
        before = len(received)
        rc = status_digest(success_env, now=base_time)
        assert rc == 0, "recovered missing snapshot should succeed"
        assert set(missing_success_counter.read_text(encoding="utf-8").splitlines()) == {
            "control-plane", "probe", "heartbeat"
        }
        new_mails = received[before:]
        assert len(new_mails) == 1, f"expected only digest after recovery, got {len(new_mails)}"
        success_subject, success_body = parsed_mail(new_mails[0])
        assert "[STATUS][prod]" in success_subject and "[STALE]" not in success_subject
        assert "FAILED" in success_body and "dependencies_healthy" in success_body
        assert "owner=client" in success_body
        success_audit = (success_state / "mail-lane.jsonl").read_text(encoding="utf-8")
        assert "stale-recovered" in success_audit and "status_digest_digest" in success_audit
        success_state_data = json.loads(
            (success_state / "status-digest-state.json").read_text(encoding="utf-8")
        )
        assert success_state_data.get("stale_alerts") == {}

        # Stale snapshot: recovery that leaves any stale reason unresolved escalates
        # and returns nonzero; only a fully fresh snapshot with advanced timestamps
        # recovers and preserves faults. Dedup keys clear after recovery so a within-
        # cooldown recurrence alarms again, while the ongoing incident still dedups.
        stale_snapshot_path = work / "status-stale-snapshot.json"
        stale_now_ctx = healthy_context(status_base)
        stale_snapshot = fresh_snapshot(base_time, [stale_now_ctx])
        stale_snapshot["generated_at"] = status_base - 1200
        stale_snapshot["last_probe_at"] = status_base - 2400
        stale_snapshot["last_heartbeat_at"] = status_base - 2400
        stale_snapshot["last_replication_success"] = status_base - 2400
        stale_snapshot["contexts"][0]["app_status_checked_at"] = status_base - 2400
        stale_snapshot["contexts"][0]["target"]["last_seen_at"] = status_base - 2400
        stale_snapshot["contexts"][0]["target"]["last_heartbeat_at"] = status_base - 2400
        stale_snapshot_path.write_text(json.dumps(stale_snapshot), encoding="utf-8")
        partial_snapshot = copy.deepcopy(stale_snapshot)
        partial_snapshot["generated_at"] = status_base
        partial_snapshot["last_probe_at"] = status_base
        partial_snapshot["last_heartbeat_at"] = status_base
        partial_snapshot["contexts"][0]["app_status_checked_at"] = status_base
        partial_snapshot["contexts"][0]["target"]["last_seen_at"] = status_base
        partial_snapshot["contexts"][0]["target"]["last_heartbeat_at"] = status_base
        partial_snapshot["contexts"][0]["interlocks"]["dependencies_healthy"] = "BLOCKED"
        partial_path = work / "status-partial-snapshot.json"
        partial_path.write_text(json.dumps(partial_snapshot), encoding="utf-8")
        full_snapshot = copy.deepcopy(partial_snapshot)
        full_ts = status_base + 600
        full_snapshot["generated_at"] = full_ts
        full_snapshot["last_probe_at"] = full_ts
        full_snapshot["last_heartbeat_at"] = full_ts
        full_snapshot["last_replication_success"] = full_ts
        full_snapshot["contexts"][0]["app_status_checked_at"] = full_ts
        full_snapshot["contexts"][0]["target"]["last_seen_at"] = full_ts
        full_snapshot["contexts"][0]["target"]["last_heartbeat_at"] = full_ts
        full_path = work / "status-full-snapshot.json"
        full_path.write_text(json.dumps(full_snapshot), encoding="utf-8")
        stale_counter = work / "status-stale-counter.txt"
        stale_recovery = work / "status-stale-recovery.json"
        write_recovery(
            stale_recovery,
            [
                ("control-plane-admin-app", "control-plane", counter_step(stale_counter, "control-plane", partial_path, stale_snapshot_path)),
                ("probe-reconcile", "probe", counter_step(stale_counter, "probe")),
                ("heartbeat-guest-agent", "heartbeat", counter_step(stale_counter, "heartbeat")),
            ],
        )
        stale_env, stale_state = scoped_env("stale", stale_snapshot_path, stale_recovery)
        before = len(received)
        rc = status_digest(stale_env, now=base_time)
        assert rc == 0, "stale path must still emit digests"
        stale_operator = [
            item for item in received[before:]
            if any("operator@selftest.localhost" in rcpt for rcpt in item["rcpt_to"])
        ]
        assert len(stale_operator) >= 1, "stale path sent no mail to the operator"
        stale_subject, stale_mail = parsed_mail(stale_operator[0])
        assert "[STALE]" in stale_subject and "snapshot:replication" in stale_mail
        assert "snapshot:writer" not in stale_mail
        stale_state_data = json.loads(
            (stale_state / "status-digest-state.json").read_text(encoding="utf-8")
        )
        assert any("snapshot:replication" in key for key in stale_state_data["stale_alerts"])
        # Stale path also emitted a [STALE]-tagged scoped digest for the partial
        # snapshot (only freshly-derived content, no stale fields presented as fresh).
        assert len(stale_operator) == 2, (
            "stale path must emit both the immediate alarm and the scoped digest",
            len(stale_operator),
        )
        stale_digest_mail = [parsed_mail(item) for item in stale_operator][1]
        assert "[STALE][STATUS][prod]" in stale_digest_mail[0], stale_digest_mail[0]
        assert "environment: prod" in stale_digest_mail[1]
        assert "blocked permissives" in stale_digest_mail[1].lower()
        # Same incident inside the cooldown is suppressed: no new stale alarm and no
        # new digest for the same UTC day.
        before = len(received)
        rc = status_digest(stale_env, now=base_time + timedelta(minutes=5))
        assert rc == 0 and len(received) == before

        # Put the snapshot copy recovery on a fresh UTC day so the recovery run's
        # scoped digest is a distinct daily delivery from the stale-path digest.
        recovered_now = base_time + timedelta(days=1)
        recovered_ts = int(recovered_now.timestamp())
        full_snapshot["generated_at"] = recovered_ts
        full_snapshot["last_probe_at"] = recovered_ts
        full_snapshot["last_heartbeat_at"] = recovered_ts
        full_snapshot["last_replication_success"] = recovered_ts
        full_snapshot["contexts"][0]["app_status_checked_at"] = recovered_ts
        full_snapshot["contexts"][0]["target"]["last_seen_at"] = recovered_ts
        full_snapshot["contexts"][0]["target"]["last_heartbeat_at"] = recovered_ts
        full_path.write_text(json.dumps(full_snapshot), encoding="utf-8")
        write_recovery(
            stale_recovery,
            [
                ("control-plane-admin-app", "control-plane", counter_step(stale_counter, "control-plane-recovery-day", full_path, stale_snapshot_path)),
                ("probe-reconcile", "probe", counter_step(stale_counter, "probe")),
                ("heartbeat-guest-agent", "heartbeat", counter_step(stale_counter, "heartbeat")),
            ],
        )
        rc = status_digest(stale_env, now=recovered_now)
        assert rc == 0, "fully advanced fresh snapshot should recover"
        new_mails = received[before:]
        recovered_operator = [
            item for item in new_mails
            if any("operator@selftest.localhost" in rcpt for rcpt in item["rcpt_to"])
        ]
        assert len(recovered_operator) == 1, (
            "recovery must not resend the already-emitted stale digests",
            len(new_mails),
        )
        recovered_subject, recovered_body = parsed_mail(recovered_operator[0])
        assert "[STALE]" not in recovered_subject and "[STATUS][prod]" in recovered_subject
        assert "FAILED" in recovered_body and "dependencies_healthy" in recovered_body
        stale_state_data = json.loads(
            (stale_state / "status-digest-state.json").read_text(encoding="utf-8")
        )
        assert stale_state_data.get("stale_alerts") == {}, stale_state_data.get("stale_alerts")

        # A recurrence after recovery must alarm because keys cleared (still inside
        # the original 30min cooldown window relative to the first alert).
        recurrence_now = recovered_now + timedelta(minutes=2)
        recurrence_ts = int(recurrence_now.timestamp())
        recurrence_snapshot = fresh_snapshot(recurrence_now, [healthy_context(recurrence_ts)])
        recurrence_snapshot["generated_at"] = recurrence_ts - 1200
        stale_snapshot_path.write_text(json.dumps(recurrence_snapshot), encoding="utf-8")
        noop_counter = work / "status-recur-counter.txt"
        write_recovery(
            stale_recovery,
            [("probe-reconcile", "probe", counter_step(noop_counter, "probe"))],
        )
        before = len(received)
        rc = status_digest(stale_env, now=recurrence_now)
        assert rc == 0, "stale recurrence must still not hard-fail"
        assert len(received) == before + 1, "dedup keys were not cleared after recovery"
        assert "[STALE]" in parsed_mail(received[-1])[0]
        before = len(received)
        rc = status_digest(stale_env, now=recurrence_now + timedelta(minutes=1))
        assert rc == 0 and len(received) == before, "recurrence did not dedup during incident"

        # Scoped daily digests: operator gets all, externals only their project/contexts,
        # empty digests are omitted, environment comes from deployment config, and
        # snapshot plaintext email/payload fields are never used or leaked.
        scope_snapshot_path = work / "status-scope-snapshot.json"
        scope_ctx_a = healthy_context(status_base, context_id="1" * 32, project_id="projA", name="Alpha Context")
        scope_ctx_b = healthy_context(status_base, context_id="2" * 32, project_id="projB", name="Beta Context")
        for ctx in (scope_ctx_a, scope_ctx_b):
            ctx["contact_email"] = "snapshot-attacker@selftest.localhost"
            ctx["notes"] = "payload-leak-me"
            ctx["target"]["network_json"] = json.dumps(
                {"secret": "supersecretvalue", "url": "https://private.selftest.localhost/path"}
            )
            ctx["alarms"] = [{"tag": "SAFE-TAG", "state": "UNACK", "priority": "low", "detail": "payload-leak-me"}]
        scope_snapshot_path.write_text(
            json.dumps(fresh_snapshot(base_time, [scope_ctx_a, scope_ctx_b])),
            encoding="utf-8",
        )
        scope_recipients = recipient_file_for(
            "scope",
            [
                {"role": "operator", "address": "operator@selftest.localhost"},
                {"role": "external", "address": "ext-a@selftest.localhost", "projects": ["projA"]},
                {"role": "external", "address": "ext-b@selftest.localhost", "contexts": ["2" * 32]},
                {"role": "external", "address": "ext-empty@selftest.localhost", "projects": ["projZ"]},
            ],
        )
        scope_counter = work / "status-scope-counter.txt"
        scope_recovery = work / "status-scope-recovery.json"
        write_recovery(scope_recovery, [("probe-reconcile", "probe", counter_step(scope_counter, "probe"))])
        scope_env, scope_state = scoped_env(
            "scope", scope_snapshot_path, scope_recovery, scope_recipients
        )
        before = len(received)
        rc = status_digest(scope_env, now=base_time)
        assert rc == 0, f"scoped digest failed rc={rc}"
        scope_mails = received[before:]
        assert len(scope_mails) == 3, f"expected operator+2 externals, got {len(scope_mails)}"
        operator_mails = [
            m for m in scope_mails
            if any("operator@selftest.localhost" in r for r in m["rcpt_to"])
        ]
        ext_a_mails = [m for m in scope_mails if any("ext-a@selftest.localhost" in r for r in m["rcpt_to"])]
        ext_b_mails = [m for m in scope_mails if any("ext-b@selftest.localhost" in r for r in m["rcpt_to"])]
        ext_empty_mails = [m for m in scope_mails if any("ext-empty@selftest.localhost" in r for r in m["rcpt_to"])]
        assert len(operator_mails) == 1 and len(ext_a_mails) == 1 and len(ext_b_mails) == 1
        assert ext_empty_mails == [], "empty external digest was not omitted"
        for item in scope_mails:
            assert "snapshot-attacker@selftest.localhost" not in " ".join(item["rcpt_to"])
        operator_body = parsed_mail(operator_mails[0])[1]
        assert "environment: prod" in operator_body and "Alpha Context" in operator_body and "Beta Context" in operator_body
        ext_a_body = parsed_mail(ext_a_mails[0])[1]
        assert "Alpha Context" in ext_a_body and "Beta Context" not in ext_a_body
        ext_b_body = parsed_mail(ext_b_mails[0])[1]
        assert "Beta Context" in ext_b_body and "Alpha Context" not in ext_b_body
        for body in (operator_body, ext_a_body, ext_b_body):
            for forbidden in (
                "supersecretvalue", "private.selftest.localhost", "payload-leak-me",
                "snapshot-attacker@selftest.localhost", "@selftest.localhost",
            ):
                assert forbidden not in body, f"digest body leaked {forbidden!r}"
        scope_audit = (scope_state / "mail-lane.jsonl").read_text(encoding="utf-8")
        scope_state_text = (scope_state / "status-digest-state.json").read_text(encoding="utf-8")
        for forbidden in (
            "operator@selftest.localhost", "ext-a@selftest.localhost",
            "ext-b@selftest.localhost", "ext-empty@selftest.localhost",
            "snapshot-attacker@selftest.localhost", "supersecretvalue",
            "private.selftest.localhost", "payload-leak-me",
        ):
            assert forbidden not in scope_audit, f"audit leaked {forbidden!r}"
            assert forbidden not in scope_state_text, f"state leaked {forbidden!r}"
        # Same-day dedup and next-day resend.
        before = len(received)
        rc = status_digest(scope_env, now=base_time + timedelta(minutes=5))
        assert rc == 0 and len(received) == before, "daily digest repeated same day"
        next_day = base_time + timedelta(days=1)
        scope_ctx_a["target"]["last_seen_at"] = int(next_day.timestamp()) - 10
        scope_ctx_a["target"]["last_heartbeat_at"] = int(next_day.timestamp()) - 10
        scope_ctx_a["app_status_checked_at"] = int(next_day.timestamp()) - 10
        scope_ctx_b["target"]["last_seen_at"] = int(next_day.timestamp()) - 10
        scope_ctx_b["target"]["last_heartbeat_at"] = int(next_day.timestamp()) - 10
        scope_ctx_b["app_status_checked_at"] = int(next_day.timestamp()) - 10
        scope_snapshot_path.write_text(
            json.dumps(fresh_snapshot(next_day, [scope_ctx_a, scope_ctx_b])),
            encoding="utf-8",
        )
        before = len(received)
        rc = status_digest(scope_env, now=next_day)
        assert rc == 0 and len(received) == before + 3, "next-day digest was not resent"

        # Empty digest omission when no contexts match and no snapshot contexts.
        empty_snapshot_path = work / "status-empty-snapshot.json"
        empty_snapshot_path.write_text(json.dumps(fresh_snapshot(base_time, [])), encoding="utf-8")
        empty_recovery = work / "status-empty-recovery.json"
        write_recovery(empty_recovery, [("probe-reconcile", "probe", counter_step(scope_counter, "probe"))])
        empty_env, empty_state = scoped_env(
            "empty", empty_snapshot_path, empty_recovery, scope_recipients
        )
        before = len(received)
        rc = status_digest(empty_env, now=base_time)
        assert rc == 0 and len(received) == before, "empty contexts sent a digest"
        empty_audit = (empty_state / "mail-lane.jsonl").read_text(encoding="utf-8")
        assert "skipped-empty" in empty_audit

        # Delivery failure returns nonzero, persists an explicit deferred digest +
        # alert (never silently dropped), and is retried after the sender recovers.
        fail_env, fail_state = scoped_env("delivery-fail", scope_snapshot_path, scope_recovery, default_recipients)
        fail_env["MAIL_LANE_ALERT_CMD"] = "sh -c false"
        before = len(received)
        rc = status_digest(fail_env, now=base_time)
        assert rc == 1, "digest delivery failure must return nonzero"
        assert len(received) == before
        fail_audit = (fail_state / "mail-lane.jsonl").read_text(encoding="utf-8")
        assert '"status": "deferred"' in fail_audit
        deferred_files = sorted((fail_state / "status-digest-deferred").glob("*.json"))
        assert deferred_files, "undeliverable digest was not persisted as deferred"
        deferred_body = deferred_files[0].read_text(encoding="utf-8")
        assert "Daily status digest" in deferred_body and "environment: prod" in deferred_body
        fail_state_data = json.loads(
            (fail_state / "status-digest-state.json").read_text(encoding="utf-8")
        )
        assert fail_state_data.get("deferred_digests"), "deferred digest lost from state"
        fail_env["MAIL_LANE_ALERT_CMD"] = status_env_base["MAIL_LANE_ALERT_CMD"]
        rc = status_digest(fail_env, now=base_time + timedelta(minutes=1))
        assert rc == 0 and len(received) == before + 1, "failed digest was not retried"

        # Stale monitoring + impossible delivery: the digest is still emitted (or
        # recorded deferred and alerted) and status_digest never returns a hard
        # failure that skips digest generation.
        stale_fail_path = work / "status-stale-fail-snapshot.json"
        stale_fail_path.write_text(json.dumps(stale_snapshot), encoding="utf-8")
        stale_fail_counter = work / "status-stale-fail-counter.txt"
        stale_fail_recovery = work / "status-stale-fail-recovery.json"
        write_recovery(
            stale_fail_recovery,
            [("probe-reconcile", "probe", counter_step(stale_fail_counter, "probe"))],
        )
        stale_fail_env, stale_fail_state = scoped_env(
            "stale-delivery-fail", stale_fail_path, stale_fail_recovery, default_recipients
        )
        # First run with a working alert command must send the immediate stale alarm
        # plus the scoped digest even though the pipeline is stale.
        before = len(received)
        rc = status_digest(stale_fail_env, now=base_time)
        stale_fail_mails = [
            parsed_mail(item) for item in received[before:]
            if any("operator@selftest.localhost" in rcpt for rcpt in item["rcpt_to"])
        ]
        assert len(stale_fail_mails) == 2, (
            "stale path must emit the stale alarm and the scoped digest",
            stale_fail_mails,
        )
        assert "[STALE]" in stale_fail_mails[0][0]
        assert "[STALE][STATUS][prod]" in stale_fail_mails[1][0]
        # A stale pipeline whose snapshot never refreshes on a fresh day with a
        # working sender still emits its scoped digest (tagged [STALE]).
        stale_fail_env["MAIL_LANE_STATUS_DIGEST_HOUR"] = "0"
        before = len(received)
        rc = status_digest(stale_fail_env, now=base_time + timedelta(days=1))
        assert rc == 0, "stale path must still not hard-fail when delivery works"
        fresh_day_mails = [
            parsed_mail(item) for item in received[before:]
            if any("operator@selftest.localhost" in rcpt for rcpt in item["rcpt_to"])
        ]
        assert any("[STALE][STATUS][prod]" in m[0] for m in fresh_day_mails), fresh_day_mails
        # A genuinely broken sender mid-stale cannot deliver; the digest must be
        # persisted as an explicit deferred record (never silently dropped).
        stale_fail_env["MAIL_LANE_ALERT_CMD"] = "sh -c false"
        rc = status_digest(stale_fail_env, now=base_time + timedelta(days=2))
        assert rc == 1, "stale + broken delivery should return nonzero"
        stale_fail_audit = (stale_fail_state / "mail-lane.jsonl").read_text(encoding="utf-8")
        assert '"status": "deferred"' in stale_fail_audit, "stale-path deferred digest not audited"
        stale_deferred = sorted((stale_fail_state / "status-digest-deferred").glob("*.json"))
        assert stale_deferred, "stale-path undeliverable digest was not persisted"
        assert "environment: prod" in stale_deferred[-1].read_text(encoding="utf-8")

        print(
            "mail-lane self-test passed: mock IMAP issue parsing/classification, "
            "dedup/no secret leakage, 24h aging alert with cooldown, declarative "
            "infra checks routed to operator+infra runtime SOPS recipients, no spam, "
            "missing operator secret fails closed without value leakage and recovers, "
            "status-digest classification/render/N-A vs fault, aging timestamp stale "
            "detection, missing/stale recovery+escalation+alarm, stale-path scoped digests "
            "still emitted or persisted deferred, recovery only after all stale clear with "
            "real faults preserved, dedup clear/recurrence, per-recipient/scoped/"
            "empty-omitted digests with environment label, and no secret/address/payload "
            "leakage"
        )
        return 0
    except Exception as exc:
        detail = f"{type(exc).__name__}: {exc}"
        if os.environ.get("MAIL_LANE_SELFTEST_DEBUG"):
            detail += " | " + "".join(
                traceback.format_exception_only(type(exc), exc)
            ).strip()
            traceback.print_exc()
        print(f"mail-lane self-test FAILED: {sanitize_text(detail)}", file=sys.stderr)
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
    subparsers.add_parser(
        "status-digest",
        help="check admin-app status-snapshot freshness, recover/alarm stale pipelines and send scoped daily digests",
    )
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
    if args.command == "status-digest":
        return status_digest(environment)
    parser.print_help()
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
