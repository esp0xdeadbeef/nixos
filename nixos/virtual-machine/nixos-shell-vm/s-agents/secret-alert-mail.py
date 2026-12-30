#!/usr/bin/env python3
"""Send operator/infra alert email over the existing SOPS mail account.

SMTP credentials are read from the decrypted SOPS env files installed at
runtime:
  /run/secrets/secret-alert-mail-account-env  (secrets/mail-account-005.yaml)
  /run/secrets/secret-alert-mailbox-env      (secrets/mailbox-011.yaml)
Recipients are resolved at runtime from decrypted mailbox/account env files:
the operator from the operator mailbox catchall/domain (or SECRET_ALERT_TO /
/run/secrets/operator-email), and optionally the infra alert account localpart
plus its mailbox domain with --include-infra. Audit records carry recipient
roles, never addresses.
"""

from __future__ import annotations

import argparse
import email.message
import json
import os
import re
import shlex
import smtplib
import socket
import ssl
import sys
import tempfile
import threading
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import unquote, urlsplit

DEFAULT_ACCOUNT_ENV = "/run/secrets/secret-alert-mail-account-env"
DEFAULT_MAILBOX_ENV = "/run/secrets/secret-alert-mailbox-env"
DEFAULT_AUDIT_FILE = "/persist/agent-queue/secret-audit.jsonl"
DEFAULT_OPERATOR_FILE = "/run/secrets/operator-email"
DEFAULT_OPERATOR_MAILBOX_ENV = "/run/secrets/mail-lane-mailbox-env"
DEFAULT_INFRA_ACCOUNT_ENV = "/run/secrets/mail-lane-infra-account-env"
DEFAULT_INFRA_MAILBOX_ENV = "/run/secrets/mail-lane-mailbox-env"
EMAIL_RE = re.compile(r"(?<![A-Za-z0-9.!#$%&'*+/=?^_`{|}~-])[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
URL_RE = re.compile(r"[A-Za-z][A-Za-z0-9+.-]*://[^\s'\"<>]+")


@dataclass
class SmtpConfig:
    host: str
    port: int
    security: str
    username: str
    password: str
    from_addr: str
    to_addrs: list[str]

    @property
    def to_addr(self) -> str:
        return self.to_addrs[0]


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def sanitize_error(value: object, limit: int = 300) -> str:
    text = URL_RE.sub("<url>", str(value))
    text = EMAIL_RE.sub("<address>", text)
    return " ".join(text.split())[:limit]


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


def bool_true(value: str) -> bool:
    return value.strip().lower() in {"1", "true", "yes", "on"}


def resolve_from_address(account: dict[str, str], mailbox: dict[str, str]) -> str:
    explicit = account.get("MAIL_ACCOUNT_FROM", "").strip()
    if explicit:
        parts = shlex.split(explicit)
        if parts and "@" in parts[-1]:
            return parts[-1].strip("<>")
    username = account.get("MAIL_ACCOUNT_USERNAME", "").strip()
    if "@" in username:
        return username
    localpart = account.get("MAIL_ACCOUNT_LOCALPART", "").strip()
    domain = mailbox.get("MAILBOX_DOMAIN", "").strip()
    if localpart and domain:
        return f"{localpart}@{domain}"
    if username:
        return username if "@" in username else f"{username}@{domain or 'localhost'}"
    raise RuntimeError("mail account env has no usable sender address")


def resolve_operator_address(
    account: dict[str, str],
    mailbox: dict[str, str],
    environment: dict[str, str],
) -> str:
    explicit = (
        environment.get("SECRET_ALERT_TO", "").strip()
        or environment.get("SECRET_ALERT_OPERATOR_EMAIL", "").strip()
    )
    if explicit:
        return explicit
    recipient_file_text = environment.get("SECRET_ALERT_RECIPIENT_FILE", "").strip()
    if recipient_file_text:
        recipient_file = Path(recipient_file_text)
        if not recipient_file.is_file():
            raise RuntimeError("recipient file is not readable")
        value = recipient_file.read_text(encoding="utf-8").strip()
        if not value or "\n" in value or "\r" in value:
            raise RuntimeError("recipient file has no usable address")
        return value
    operator_file = Path(
        environment.get("SECRET_ALERT_OPERATOR_FILE", DEFAULT_OPERATOR_FILE)
    )
    if operator_file.is_file():
        value = operator_file.read_text(encoding="utf-8").strip()
        if value:
            return value
    operator_mailbox = parse_env_file(
        Path(
            environment.get(
                "SECRET_ALERT_OPERATOR_MAILBOX_ENV", DEFAULT_OPERATOR_MAILBOX_ENV
            )
        )
    )
    for source in (operator_mailbox, mailbox):
        target = source.get("MAILBOX_CATCHALL", "").strip()
        domain = source.get("MAILBOX_DOMAIN", "").strip()
        if target and domain:
            return target if "@" in target else f"{target}@{domain}"
    raise RuntimeError("no operator recipient configured from runtime SOPS env")


def resolve_infra_address(environment: dict[str, str]) -> str:
    account = parse_env_file(
        Path(environment.get("SECRET_ALERT_INFRA_ACCOUNT_ENV", DEFAULT_INFRA_ACCOUNT_ENV))
    )
    mailbox = parse_env_file(
        Path(environment.get("SECRET_ALERT_INFRA_MAILBOX_ENV", DEFAULT_INFRA_MAILBOX_ENV))
    )
    localpart = account.get("MAIL_ACCOUNT_LOCALPART", "").strip()
    domain = mailbox.get("MAILBOX_DOMAIN", "").strip()
    if not localpart or not domain:
        raise RuntimeError("infra alert recipient is not configured in runtime SOPS env")
    return f"{localpart}@{domain}"


def resolve_issue_inbox_address(mailbox: dict[str, str]) -> str:
    localpart = (
        mailbox.get("MAILBOX_STATUS_REPORT_LOCALPART", "").strip()
        or mailbox.get("MAILBOX_ISSUE_INBOX_LOCALPART", "").strip()
    )
    domain = mailbox.get("MAILBOX_DOMAIN", "").strip()
    if not localpart or not domain:
        raise RuntimeError("issue inbox recipient is not configured in runtime SOPS env")
    return f"{localpart}@{domain}"


def resolve_config(
    account: dict[str, str],
    mailbox: dict[str, str],
    environment: dict[str, str],
    *,
    include_infra: bool = False,
    issue_inbox_only: bool = False,
) -> SmtpConfig:
    outgoing = (
        environment.get("SECRET_ALERT_SMTP_URL", "").strip()
        or account.get("MAIL_ACCOUNT_OUTGOING", "").strip()
    )
    scheme = "smtps"
    host = ""
    port: int | None = None
    username = account.get("MAIL_ACCOUNT_USERNAME", "").strip()
    password = account.get("MAIL_ACCOUNT_PASSWORD", "").strip()

    if outgoing:
        parsed = urlsplit(outgoing)
        scheme = parsed.scheme.lower() or "smtps"
        host = parsed.hostname or ""
        port = parsed.port
        if parsed.username:
            username = unquote(parsed.username)
        if parsed.password:
            password = unquote(parsed.password)
    else:
        host = (
            environment.get("SECRET_ALERT_SMTP_HOST", "").strip()
            or account.get("MAIL_ACCOUNT_SMTP_HOST", "").strip()
            or mailbox.get("MAILBOX_SMTP_HOST", "").strip()
            or mailbox.get("MAILBOX_MAIL_HOST", "").strip()
            or account.get("MAIL_ACCOUNT_MAIL_HOST", "").strip()
        )

    port_text = (
        environment.get("SECRET_ALERT_SMTP_PORT", "").strip()
        or account.get("MAIL_ACCOUNT_SMTP_PORT", "").strip()
        or mailbox.get("MAILBOX_SMTP_PORT", "").strip()
    )
    if port is None and port_text:
        port = int(port_text)
    if port is None:
        port = 465 if scheme == "smtps" else 587

    security = (
        environment.get("SECRET_ALERT_SMTP_SECURITY", "").strip().lower()
        or ("ssl" if scheme == "smtps" or port == 465 else "starttls")
    )
    if security not in {"ssl", "starttls", "plain"}:
        raise RuntimeError(f"unsupported SECRET_ALERT_SMTP_SECURITY: {security}")
    if not host:
        raise RuntimeError("mail account/mailbox env has no SMTP host")

    from_addr = resolve_from_address(account, mailbox)
    if not username:
        username = from_addr
    if issue_inbox_only:
        to_addrs = [resolve_issue_inbox_address(mailbox)]
    else:
        to_addrs = [resolve_operator_address(account, mailbox, environment)]
        if include_infra:
            infra = resolve_infra_address(environment)
            if infra not in to_addrs:
                to_addrs.append(infra)

    return SmtpConfig(
        host=host,
        port=port,
        security=security,
        username=username,
        password=password,
        from_addr=from_addr,
        to_addrs=to_addrs,
    )


def build_message(
    cfg: SmtpConfig,
    *,
    kind: str,
    tool: str,
    target: str,
    reason: str,
    task_id: str,
    priority: str,
    repo: str,
    cwd: str,
    subject: str = "",
    body: str = "",
) -> email.message.EmailMessage:
    msg = email.message.EmailMessage()
    msg["From"] = cfg.from_addr
    msg["To"] = ", ".join(cfg.to_addrs)
    if subject:
        msg["Subject"] = subject
    else:
        msg["Subject"] = f"[s-agents][{priority or 'P000'} secret {kind}] {tool} read of secret material"
    if body:
        msg.set_content(body)
    else:
        msg.set_content(
            "\n".join(
                [
                    "A P000-P099 task on s-agents accessed secret material.",
                    "",
                    f"time: {now()}",
                    f"kind: {kind}",
                    f"decision: {'blocked' if kind == 'error' else 'allowed-with-warning'}",
                    f"task_id: {task_id or 'unknown'}",
                    f"priority: {priority or 'unknown'}",
                    f"repo: {repo or 'unknown'}",
                    f"tool: {tool}",
                    f"target: {target}",
                    f"reason: {reason}",
                    f"cwd: {cwd or 'unknown'}",
                    "",
                    "Good-faith agent guard, not a security boundary. See /persist/agent-queue/secret-audit.jsonl.",
                ]
            )
        )
    return msg


def send_message(cfg: SmtpConfig, msg: email.message.EmailMessage, timeout: int = 15) -> None:
    context = ssl.create_default_context()
    if cfg.security == "ssl":
        with smtplib.SMTP_SSL(cfg.host, cfg.port, timeout=timeout, context=context) as smtp:
            if cfg.password:
                smtp.login(cfg.username, cfg.password)
            smtp.send_message(msg)
        return
    with smtplib.SMTP(cfg.host, cfg.port, timeout=timeout) as smtp:
        smtp.ehlo()
        if cfg.security == "starttls" and smtp.has_extn("starttls"):
            smtp.starttls(context=context)
            smtp.ehlo()
        if cfg.password:
            smtp.login(cfg.username, cfg.password)
        smtp.send_message(msg)


def append_audit(path: Path, record: dict) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(record, sort_keys=True) + "\n")
    except OSError as exc:
        print(f"secret-alert-mail: audit write failed: {exc}", file=sys.stderr)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kind", default="warning")
    parser.add_argument("--tool", default="bash")
    parser.add_argument("--target", default="unknown")
    parser.add_argument("--reason", default="")
    parser.add_argument("--task-id", default="")
    parser.add_argument("--priority", default="")
    parser.add_argument("--repo", default="")
    parser.add_argument("--cwd", default="")
    parser.add_argument("--session-id", default="")
    parser.add_argument("--audit-file", default=DEFAULT_AUDIT_FILE)
    parser.add_argument("--to", default="")
    parser.add_argument("--subject", default="")
    parser.add_argument("--body", default="")
    parser.add_argument("--body-stdin", action="store_true", help="read the message body from stdin")
    parser.add_argument("--recipient-file", default="", help="read the recipient address from this runtime file")
    parser.add_argument("--include-infra", action="store_true")
    parser.add_argument(
        "--issue-mailbox-only",
        action="store_true",
        help="send only to the issue mailbox address resolved from the mailbox SOPS env",
    )
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args(argv)

    if args.selftest:
        return selftest()

    environment = os.environ.copy()
    if args.to:
        environment["SECRET_ALERT_TO"] = args.to
    if args.recipient_file:
        environment["SECRET_ALERT_RECIPIENT_FILE"] = args.recipient_file
    body = sys.stdin.read() if args.body_stdin else args.body
    audit_file = Path(args.audit_file)
    try:
        account = parse_env_file(
            Path(environment.get("SECRET_ALERT_ACCOUNT_ENV", DEFAULT_ACCOUNT_ENV))
        )
        mailbox = parse_env_file(
            Path(environment.get("SECRET_ALERT_MAILBOX_ENV", DEFAULT_MAILBOX_ENV))
        )
        include_infra = args.include_infra or bool_true(
            environment.get("SECRET_ALERT_INCLUDE_INFRA", "")
        )
        issue_inbox_only = args.issue_mailbox_only or bool_true(
            environment.get("SECRET_ALERT_ISSUE_INBOX_ONLY", "")
        )
        cfg = resolve_config(
            account,
            mailbox,
            environment,
            include_infra=include_infra,
            issue_inbox_only=issue_inbox_only,
        )
        msg = build_message(
            cfg,
            kind=args.kind,
            tool=args.tool,
            target=args.target,
            reason=args.reason,
            task_id=args.task_id,
            priority=args.priority,
            repo=args.repo,
            cwd=args.cwd,
            subject=args.subject,
            body=body,
        )
        send_message(cfg, msg)
        append_audit(
            audit_file,
            {
                "timestamp": now(),
                "event": "email_delivery",
                "status": "sent",
                "kind": args.kind,
                "recipient_roles": (
                    ["issue-mailbox"]
                    if issue_inbox_only
                    else ["operator"] + (["infra"] if include_infra else [])
                ),
                "task_id": args.task_id or None,
                "tool": args.tool,
                "target": args.target,
            },
        )
        return 0
    except Exception as exc:
        append_audit(
            audit_file,
            {
                "timestamp": now(),
                "event": "email_delivery",
                "status": "failed",
                "kind": args.kind,
                "task_id": args.task_id or None,
                "tool": args.tool,
                "target": args.target,
                "error": sanitize_error(exc),
            },
        )
        print(f"secret-alert-mail: send failed: {sanitize_error(exc)}", file=sys.stderr)
        return 1


def selftest() -> int:
    work = Path(tempfile.mkdtemp(prefix="secret-alert-mail-selftest-"))
    received: list[dict] = []
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    port = listener.getsockname()[1]
    stop = threading.Event()

    def serve() -> None:
        try:
            listener.settimeout(5)
            conn, _ = listener.accept()
        except OSError:
            return
        with conn:
            f = conn.makefile("rwb", buffering=0)
            f.write(b"220 selftest ESMTP\r\n")
            data_mode = False
            data_lines: list[bytes] = []
            meta: dict[str, str] = {}
            for raw in f:
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                if data_mode:
                    if line == ".":
                        data_mode = False
                        received.append({"data": b"\n".join(data_lines).decode("utf-8", "replace"), **meta})
                        f.write(b"250 OK\r\n")
                    else:
                        data_lines.append(raw.rstrip(b"\r\n"))
                    continue
                upper = line.upper()
                if upper.startswith("EHLO") or upper.startswith("HELO"):
                    f.write(b"250-selftest\r\n250 OK\r\n")
                elif upper.startswith("MAIL FROM"):
                    meta["mail_from"] = line.split(":", 1)[1].strip()
                    f.write(b"250 OK\r\n")
                elif upper.startswith("RCPT TO"):
                    meta["rcpt_to"] = line.split(":", 1)[1].strip()
                    f.write(b"250 OK\r\n")
                elif upper == "DATA":
                    data_mode = True
                    f.write(b"354 End data with <CR><LF>.<CR><LF>\r\n")
                elif upper == "QUIT":
                    f.write(b"221 Bye\r\n")
                    break
                else:
                    f.write(b"250 OK\r\n")

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    try:
        account_env = work / "account.env"
        mailbox_env = work / "mailbox.env"
        account_env.write_text(
            "MAIL_ACCOUNT_LOCALPART=alert\nMAIL_ACCOUNT_SERVER=false\nMAIL_ACCOUNT_SMTP_HOST=127.0.0.1\n",
            encoding="utf-8",
        )
        mailbox_env.write_text(
            "MAILBOX_DOMAIN=selftest.localhost\n"
            "MAILBOX_STATUS_REPORT_LOCALPART=status-inbox\n",
            encoding="utf-8",
        )
        environment = {
            "SECRET_ALERT_ACCOUNT_ENV": str(account_env),
            "SECRET_ALERT_MAILBOX_ENV": str(mailbox_env),
            "SECRET_ALERT_SMTP_HOST": "127.0.0.1",
            "SECRET_ALERT_SMTP_PORT": str(port),
            "SECRET_ALERT_SMTP_SECURITY": "plain",
            "SECRET_ALERT_TO": "operator@selftest.localhost",
        }
        account = parse_env_file(account_env)
        mailbox = parse_env_file(mailbox_env)
        cfg = resolve_config(account, mailbox, environment)
        assert cfg.host == "127.0.0.1" and cfg.port == port and cfg.security == "plain"
        assert cfg.from_addr == "alert@selftest.localhost" and cfg.to_addr == "operator@selftest.localhost"
        issue_cfg = resolve_config(
            account, mailbox, environment, issue_inbox_only=True
        )
        assert issue_cfg.to_addrs == ["status-inbox@selftest.localhost"], issue_cfg.to_addrs
        msg = build_message(
            cfg,
            kind="error",
            tool="bash",
            target="sops decrypt",
            reason="direct plaintext display",
            task_id="p0-selftest",
            priority="P000",
            repo="nixos",
            cwd="/tmp/repo",
        )
        send_message(cfg, msg, timeout=5)
        thread.join(timeout=5)
        assert received, "mock SMTP server received no message"
        assert "Subject: [s-agents][P000 secret error]" in received[0]["data"], received[0]["data"]
        assert "To: operator@selftest.localhost" in received[0]["data"]
        assert "p0-selftest" in received[0]["data"]
        stop.set()
        print("secret-alert-mail self-test passed: env parse, SMTP send, message headers/body")
        return 0
    except Exception as exc:
        print(f"secret-alert-mail self-test FAILED: {exc}", file=sys.stderr)
        return 1
    finally:
        stop.set()
        try:
            listener.close()
        except OSError:
            pass
        import shutil

        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
