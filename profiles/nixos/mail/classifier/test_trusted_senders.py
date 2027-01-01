#!/usr/bin/env python3
"""Hermetic trusted-sender tests for the mail classifier.

Uses only synthetic addresses/domains, a local TLS mock IMAP server and a local
mock HTTP server for Ollama and Authentik. No real mailbox or model is touched.
"""

import json
import os
import re
import shlex
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DEFAULT_CLASSIFIER = Path(__file__).with_name("classifier.py")

TEST_CERT = """-----BEGIN CERTIFICATE-----
MIIDJzCCAg+gAwIBAgIUTtGZeoID2qqE+qJcFeDvT1ttl1kwDQYJKoZIhvcNAQEL
BQAwFDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIzMDE1NDUzM1oYDzIxMjYx
MjA2MTU0NTMzWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwggEiMA0GCSqGSIb3DQEB
AQUAA4IBDwAwggEKAoIBAQC6Wl0cgSbGf556LnCFP0LaMIpEhhddEKVHzhbRTC6I
dFUCNpjbjzj53THjpJYVnBFtcZ/bH6A2XIsKbT65HyUcVdw/60B8txhVew38SeYP
Fkr74YrJoJAT9C9rwzEyMBsNLMuPykgTwkJSrAwW22wpSxN1tgivNMzAxFMY8B9P
T36KXCJ64/D1U9SsejdcJ41oyd/pxluWG6cNzQMnyw1J9gBrpelIn7Yb6r9GBHX5
ET/nMTbKatNCpcxynt7girBO47VjfPHXcouGC9hf/xKvFTE+0UZafw9rSb2TsEAX
spxI1Rp3N0G0M+teo3cQjW5x1DIdN4Pa9Fh0F2KyZNDZAgMBAAGjbzBtMB0GA1Ud
DgQWBBR3MJ+bEIlpVdNTPr9kkP6ksKjqMTAfBgNVHSMEGDAWgBR3MJ+bEIlpVdNT
Pr9kkP6ksKjqMTAPBgNVHRMBAf8EBTADAQH/MBoGA1UdEQQTMBGCCWxvY2FsaG9z
dIcEfwAAATANBgkqhkiG9w0BAQsFAAOCAQEAr46wkO2QKP9wDL/ZfOm/cJki6LEM
z8eaiCZzt+0Iv5VKxeNZ9YtjJeW/hlXlL4T5+NpLQdmn2SeTavoT85uQvvM7kViD
T3cggP61yoDSls7aFMf6g8GbV+DBm/ugAU2AYmVLYBerv9Ah3cPpqYSvBb/sCXOG
HQ9xEXH56oBlkeL/kTrM0GVLmDetoJzV0odD5TRCPwv87Y0wHa0pO3dhnJY/cEJ8
hWBQHAqsIS9aPNDwyVMNJfsFgsssreBhcCZt6B8IX/gah3a6q6Ni/nDLt41xPFm8
kmoXJNvg6Jhkr5sW+/dLNFrwmD1niEfyY2vyEby8Ga7ilxjmRwRH4rUFZg==
-----END CERTIFICATE-----"""
TEST_KEY = """-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC6Wl0cgSbGf556
LnCFP0LaMIpEhhddEKVHzhbRTC6IdFUCNpjbjzj53THjpJYVnBFtcZ/bH6A2XIsK
bT65HyUcVdw/60B8txhVew38SeYPFkr74YrJoJAT9C9rwzEyMBsNLMuPykgTwkJS
rAwW22wpSxN1tgivNMzAxFMY8B9PT36KXCJ64/D1U9SsejdcJ41oyd/pxluWG6cN
zQMnyw1J9gBrpelIn7Yb6r9GBHX5ET/nMTbKatNCpcxynt7girBO47VjfPHXcouG
C9hf/xKvFTE+0UZafw9rSb2TsEAXspxI1Rp3N0G0M+teo3cQjW5x1DIdN4Pa9Fh0
F2KyZNDZAgMBAAECggEAAZnTIPKPFbd08hHCD7L6bQtrtKj+PGNvOA2yLnwcDjoJ
nOpBJ+m0EJlw20bHr0nW8HzAZc6AvtbOrvk/R7HXzMWEDdyEgk3EXL+g4CD2Y/zK
Ch3m5lKFylYXrjJQEuFM6jEPUp3nPpw1m6Y0uGGMLVKiySkWLAMlGybUm+s8KZ8+
cit/LI/E77jRquYsP0xVT1xDCIdVcHvUzZFPfOVpmP9uoXHYcMzULb9QZP30M2bF
MNSVz0UsFRXg84wBRG/XrZzp2/jPYYHQS3B8hoMI2/858h9BmhAfuu8TMM9sCsYT
bM3txxdQujqDDCgBn7/1+FiVQK3qist2wmdwfEKv3QKBgQDlgp70mZyYdHNFTxxa
tBb4aLnJGdDdpjxlRJsymZSFq67eMhK9n6bRM8nXkE18V1wIo7c5ut9Hdnn9Sizw
tRa3zniMVEsPpW1PmIJKqmQa1J31zfCm8hNk2iALJg1vJz5UKOf3trLKpsp/HDRh
JA4AnrbtEtgL4tcQIkECH19vhwKBgQDP3JFe9jiRkrjSyh06HKkWRryy30CIem9E
yZkCBk0KYycEuZXzcALoSE1m43tSI1AAbPTsTWS8VYKkONWYe+Ld6+pDfAUpcK55
pyhDI2PHo9yoaYKft6oOHx66NeIWa6BMRYGPav1/5jK7h4ZgJuOXhKc6doQy/DQ4
dwhx/VgUnwKBgBB/djuw+x++ZzbZO/mNLoWGyawaDfiQ5ZCGAP3/Kjz9nWFdihlV
a6FoLp8vQVKp2PTKB/a/ZyN08cnyVg6rhcmKrwGvYYHra1MobF0/qFiBZiVwO1dU
2W4Le/gxMRAHaySTmDEnUezdVnsSpPVCqTsELbQXAa7BDKKdQ70KUkrrAoGBAMZU
qtB1FtyvpnJaLzD3j86ViA8UPbr7N5fm03u/D1tN6Dj160HwKpYABvqZK13gG8GM
NNYTsn6RCKoxIHzyGDGvnELv3uz/ezrQZ/ZHmjku/KgkpGJJGJWI1ATQzPyfjL+5
wjlZ2K9kshuE4I52DMrR485ArzsGsbz+tqwtExH5AoGAURU0dcil9Z1L5W/UGHch
3vn4PEM08hZgajquTATLlsz4guqwZ3Bz4S1npquXTa2xmXXG7J4uNOI+dGMR32r0
ta47NZhUuY5omA9xRQjmuG/EMi8CSNthmRwc4J/fqP9amlQQ2BdMSAoyNnlBGPlo
UtFWY4wCeDv/YF/EuqyIc/s=
-----END PRIVATE KEY-----"""


def synthetic_message(
    sender: str,
    subject: str = "Test",
    body: str = "Testbericht",
    uid_domain: str = "example.invalid",
) -> bytes:
    return (
        f"From: {sender}\r\n"
        "To: mailbox@example.invalid\r\n"
        f"Subject: {subject}\r\n"
        "Date: Thu, 01 Jan 2026 00:00:00 +0000\r\n"
        f"Message-ID: <{subject.replace(' ', '-').lower()}@{uid_domain}>\r\n"
        "Content-Type: text/plain; charset=utf-8\r\n"
        "\r\n"
        f"{body}\r\n"
    ).encode("utf-8")


class MockImapServer:
    def __init__(self) -> None:
        self.mailboxes: dict[str, list[dict]] = {"INBOX": [], "Junk": []}
        self.subscriptions: set[str] = set()
        self.created: list[str] = []
        self.moves: list[tuple[str, str, str]] = []
        self.appends: list[tuple[str, bytes]] = []
        self.connections = 0
        self.lock = threading.Lock()
        self._tempdir = tempfile.TemporaryDirectory()
        cert_path = Path(self._tempdir.name) / "cert.pem"
        key_path = Path(self._tempdir.name) / "key.pem"
        cert_path.write_text(TEST_CERT)
        key_path.write_text(TEST_KEY)
        self.cert_path = cert_path
        self.ssl_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ssl_context.load_cert_chain(cert_path, key_path)
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen()
        self.port = self.listener.getsockname()[1]
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def add_mailbox(self, name: str, messages: list[bytes]) -> None:
        with self.lock:
            self.mailboxes[name] = [
                {"uid": index, "raw": raw}
                for index, raw in enumerate(messages, start=1)
            ]

    def mailbox_counts(self) -> dict[str, int]:
        with self.lock:
            return {name: len(items) for name, items in self.mailboxes.items()}

    def close(self) -> None:
        self._stop.set()
        try:
            self.listener.close()
        except OSError:
            pass
        self._thread.join(timeout=2)
        self._tempdir.cleanup()

    def _accept_loop(self) -> None:
        while not self._stop.is_set():
            try:
                connection, _ = self.listener.accept()
            except OSError:
                break
            with self.lock:
                self.connections += 1
            threading.Thread(
                target=self._handle_connection,
                args=(connection,),
                daemon=True,
            ).start()

    def _new_uid(self, mailbox: str) -> int:
        existing = self.mailboxes.setdefault(mailbox, [])
        return max((item["uid"] for item in existing), default=0) + 1

    def _matches(self, name: str, pattern: str) -> bool:
        if pattern.endswith("*"):
            return name.startswith(pattern[:-1])
        return name == pattern

    def _handle_connection(self, connection: socket.socket) -> None:
        try:
            tls = self.ssl_context.wrap_socket(connection, server_side=True)
        except OSError:
            connection.close()
            return
        stream = tls.makefile("rb")
        selected: str | None = None

        def send(payload: bytes) -> None:
            tls.sendall(payload)

        send(b"* OK [CAPABILITY IMAP4rev1 UIDPLUS MOVE] Mock IMAP ready\r\n")
        try:
            while True:
                line = stream.readline()
                if not line:
                    break
                literal = None
                literal_match = re.search(rb"\{(\d+)\}\r?$", line.rstrip(b"\r\n"))
                if literal_match:
                    size = int(literal_match.group(1))
                    line = line[: literal_match.start()].rstrip() + b"\r\n"
                    send(b"+ Ready for literal\r\n")
                    literal = stream.read(size)
                    stream.readline()
                tokens = shlex.split(
                    line.decode("utf-8", errors="replace").strip()
                )
                if not tokens:
                    continue
                tag, command = tokens[0], tokens[1].upper()
                args = tokens[2:]
                prefix = tag.encode() + b" "

                if command == "CAPABILITY":
                    send(b"* CAPABILITY IMAP4rev1 UIDPLUS MOVE\r\n")
                    send(prefix + b"OK CAPABILITY completed\r\n")
                elif command == "LOGIN":
                    send(prefix + b"OK LOGIN completed\r\n")
                elif command == "NOOP":
                    send(prefix + b"OK NOOP completed\r\n")
                elif command == "LOGOUT":
                    send(b"* BYE Mock IMAP logging out\r\n")
                    send(prefix + b"OK LOGOUT completed\r\n")
                    break
                elif command == "LIST":
                    pattern = args[1] if len(args) > 1 else ""
                    with self.lock:
                        names = sorted(self.mailboxes)
                    for name in names:
                        if self._matches(name, pattern):
                            escaped = name.replace('"', '\\"')
                            send(
                                f'* LIST (\\HasNoChildren) "/" "{escaped}"\r\n'.encode()
                            )
                    send(prefix + b"OK LIST completed\r\n")
                elif command in {"SELECT", "EXAMINE"}:
                    mailbox = args[0] if args else "INBOX"
                    with self.lock:
                        exists = mailbox in self.mailboxes
                        count = len(self.mailboxes.get(mailbox, []))
                    if not exists:
                        send(prefix + b"NO no such mailbox\r\n")
                        continue
                    selected = mailbox
                    mode = b"READ-ONLY" if command == "EXAMINE" else b"READ-WRITE"
                    send(f"* {count} EXISTS\r\n".encode())
                    send(b"* 0 RECENT\r\n")
                    send(b"* FLAGS (\\Seen)\r\n")
                    send(b"* OK [UIDVALIDITY 1] Mock selected\r\n")
                    send(
                        prefix
                        + b"OK ["
                        + mode
                        + b"] "
                        + command.encode()
                        + b" completed\r\n"
                    )
                elif command == "CREATE":
                    mailbox = args[0]
                    with self.lock:
                        if mailbox not in self.mailboxes:
                            self.mailboxes[mailbox] = []
                            self.created.append(mailbox)
                    send(prefix + b"OK CREATE completed\r\n")
                elif command == "SUBSCRIBE":
                    with self.lock:
                        self.subscriptions.add(args[0])
                    send(prefix + b"OK SUBSCRIBE completed\r\n")
                elif command == "APPEND":
                    mailbox = args[0]
                    with self.lock:
                        item = self.mailboxes.setdefault(mailbox, [])
                        uid = self._new_uid(mailbox)
                        item.append({"uid": uid, "raw": literal or b""})
                        self.appends.append((mailbox, literal or b""))
                    send(prefix + b"OK APPEND completed\r\n")
                elif command == "UID":
                    subcommand = args[0].upper()
                    rest = args[1:]
                    if subcommand == "SEARCH":
                        with self.lock:
                            items = list(self.mailboxes.get(selected or "", []))
                        uids = [str(item["uid"]) for item in items]
                        if "HEADER" in rest:
                            needle = rest[-1].encode()
                            uids = [
                                str(item["uid"])
                                for item in items
                                if needle in item["raw"]
                            ]
                        send(f"* SEARCH {' '.join(uids)}\r\n".encode())
                        send(prefix + b"OK SEARCH completed\r\n")
                    elif subcommand == "FETCH":
                        uid = rest[0]
                        spec = " ".join(rest[1:])
                        with self.lock:
                            items = list(self.mailboxes.get(selected or "", []))
                        item = next(
                            (entry for entry in items if str(entry["uid"]) == uid),
                            None,
                        )
                        if item is None:
                            send(prefix + b"NO no such message\r\n")
                            continue
                        if "HEADER.FIELDS" in spec:
                            match = re.search(
                                rb"(?im)^From:.*(?:\r?\n[ \t].*)*",
                                item["raw"],
                            )
                            data = (
                                (match.group(0) if match else b"From: unknown\r\n")
                                .rstrip(b"\r\n")
                                + b"\r\n\r\n"
                            )
                            label = b"BODY[HEADER.FIELDS (FROM)]"
                        else:
                            data = item["raw"]
                            label = b"BODY[]"
                        send(
                            f"* 1 FETCH (UID {uid} ".encode()
                            + label
                            + f" {{{len(data)}}}\r\n".encode()
                            + data
                            + b")\r\n"
                        )
                        send(prefix + b"OK FETCH completed\r\n")
                    elif subcommand == "MOVE":
                        uid, destination = rest[0], rest[1]
                        with self.lock:
                            source_items = self.mailboxes.get(selected or "", [])
                            item = next(
                                (
                                    entry
                                    for entry in source_items
                                    if str(entry["uid"]) == uid
                                ),
                                None,
                            )
                            if item is not None:
                                source_items.remove(item)
                                dest_items = self.mailboxes.setdefault(
                                    destination, []
                                )
                                dest_items.append(
                                    {
                                        "uid": self._new_uid(destination),
                                        "raw": item["raw"],
                                    }
                                )
                                self.moves.append(
                                    (selected or "", uid, destination)
                                )
                        send(prefix + b"OK MOVE completed\r\n")
                    else:
                        send(prefix + b"BAD unsupported UID command\r\n")
                else:
                    send(prefix + b"BAD unsupported command\r\n")
        except OSError:
            pass
        finally:
            try:
                stream.close()
                tls.close()
            except OSError:
                pass


class MockHttpState:
    def __init__(self, model: str = "synthetic:test") -> None:
        self.model = model
        self.generate_requests: list[dict] = []
        self.authentik_requests: list[str] = []
        self.authentik_status = 200
        self.authentik_group_pk = "group-1"
        self.authentik_group_name = "autopersist-clients"
        # Per-request failure injection keyed by a substring of the prompt
        # (e.g. the synthetic sender). "json_decode" returns a malformed
        # classification payload; 4xx/5xx are returned as raw HTTP statuses.
        self.failures: dict[str, str] = {}
        self.default_label = "personal"
        self.default_confidence = 0.95
        self.default_reply = True


class MockHttpHandler(BaseHTTPRequestHandler):
    state: MockHttpState

    def log_message(self, format: str, *args) -> None:
        return

    def _send_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path.endswith("/api/tags"):
            self._send_json(200, {"models": [{"name": self.state.model}]})
            return
        if "/core/groups/" in parsed.path:
            self.state.authentik_requests.append(self.path)
            if self.state.authentik_status != 200:
                self._send_json(
                    self.state.authentik_status, {"detail": "failure"}
                )
                return
            query = urllib.parse.parse_qs(parsed.query)
            name = query.get("name", [self.state.authentik_group_name])[0]
            self._send_json(
                200,
                {
                    "results": [
                        {
                            "pk": self.state.authentik_group_pk,
                            "name": name,
                            "users": ["customer-pk"],
                        }
                    ]
                },
            )
            return
        if "/core/users/" in parsed.path:
            self.state.authentik_requests.append(self.path)
            if self.state.authentik_status != 200:
                self._send_json(
                    self.state.authentik_status, {"detail": "failure"}
                )
                return
            self._send_json(
                200,
                {
                    "results": [
                        {
                            "pk": "customer-pk",
                            "is_active": True,
                            "email": "customer@example.invalid",
                            "groups": [],
                        },
                        {
                            "pk": "other-pk",
                            "is_active": True,
                            "email": "other@example.invalid",
                            "groups": [],
                        },
                        {
                            "pk": "inactive-pk",
                            "is_active": False,
                            "email": "inactive@example.invalid",
                            "groups": ["group-1"],
                        },
                    ],
                    "pagination": {"next": None},
                },
            )
            return
        self._send_json(404, {"detail": "not found"})

    def do_POST(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        if not parsed.path.endswith("/api/generate"):
            self._send_json(404, {"detail": "not found"})
            return
        length = int(self.headers.get("Content-Length", "0"))
        payload = json.loads(self.rfile.read(length))
        self.state.generate_requests.append(payload)
        prompt = json.loads(payload["prompt"])
        instruction = prompt["instruction"]
        email_text = json.dumps(prompt.get("email", {}))
        for needle, failure in self.state.failures.items():
            if needle in email_text:
                if failure == "json_decode":
                    self._send_json(200, {"response": "not-json{"})
                    return
                if failure.isdigit():
                    self._send_json(int(failure), {"detail": "injected"})
                    return
                if failure == "bad_schema":
                    self._send_json(
                        200,
                        {
                            "response": json.dumps(
                                {
                                    "label": "not-a-label",
                                    "confidence": 0.5,
                                    "reason": "x",
                                    "reply_recommended": False,
                                    "reply_body": "",
                                }
                            )
                        },
                    )
                    return
        if "Security scan of an untrusted email" in instruction:
            sender = prompt["email"].get("from", "").lower()
            result = {
                "is_malicious": "phishing" in sender,
                "reason": "verdacht" if "phishing" in sender else "veilig",
            }
        else:
            result = {
                "label": self.state.default_label,
                "confidence": self.state.default_confidence,
                "reason": "menselijk bericht",
                "reply_recommended": self.state.default_reply,
                "reply_body": "Bedankt voor je bericht."
                if self.state.default_reply
                else "",
            }
        self._send_json(200, {"response": json.dumps(result)})


def start_http(state: MockHttpState) -> tuple[ThreadingHTTPServer, str]:
    handler = type("BoundMockHttpHandler", (MockHttpHandler,), {"state": state})
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, f"http://127.0.0.1:{server.server_address[1]}"


def classifier_config(
    env_file: Path,
    ollama_url: str,
    *,
    dry_run: bool = False,
    trash_first: bool = False,
    state_file: Path | None = None,
) -> dict:
    config = {
        "destinations": {
            "junk": "Junk",
            "action": "Sorted/Action",
            "finance": "Sorted/Finance",
            "receipt": "Sorted/Receipts",
            "account": "Sorted/Accounts",
            "newsletter": "Sorted/Newsletters",
            "notification": "Sorted/Notifications",
            "personal": "Sorted/Personal",
            "other": "Sorted/Other",
            "review": "Sorted/Review",
        },
        "trustedDestinations": {
            "service": "Sorted/Services",
            "customer": "Sorted/Customers",
        },
        "dryRun": dry_run,
        "feedbackMailbox": "Drafts/Classifier Feedback",
        "replyMailbox": "Drafts/Classifier Replies",
        "quarantineMailbox": "Quarantine",
        "poisonMaxAttempts": 3,
        "trashFirst": trash_first,
        "trashMailbox": "Trash",
        "imapTimeoutSeconds": 5,
        "maximumBodyCharacters": 16000,
        "maxMessagesPerMailbox": 25,
        "minimumConfidence": 0.62,
        "lowConfidenceLabel": "review",
        "sharedNamespacePrefix": "s/",
        "trustedSendersEnvFile": str(env_file),
        "authentikTimeoutSeconds": 5,
        "maxJunkScanMessages": 1000,
        "ollama": {
            "baseUrl": ollama_url,
            "model": "synthetic:test",
            "numCtx": 4096,
            "timeoutSeconds": 5,
        },
    }
    if state_file is not None:
        config["stateFile"] = str(state_file)
    return config


def run_classifier(
    classifier_path: Path,
    config: dict,
    imap_server: MockImapServer,
    workdir: Path,
) -> tuple[subprocess.CompletedProcess, list[dict]]:
    config_path = workdir / "config.json"
    config_path.write_text(json.dumps(config))
    env = os.environ.copy()
    env["SSL_CERT_FILE"] = str(imap_server.cert_path)
    env["NIX_SSL_CERT_FILE"] = str(imap_server.cert_path)
    env["MAIL_CLASSIFIER_ACCOUNT_ID"] = "set/account"
    env["MAIL_CLASSIFIER_IMAP_HOST"] = "127.0.0.1"
    env["MAIL_CLASSIFIER_IMAP_PORT"] = str(imap_server.port)
    env["MAIL_CLASSIFIER_IMAP_USERNAME"] = "mailbox@example.invalid"
    env["MAIL_CLASSIFIER_IMAP_PASSWORD"] = "synthetic-password"
    completed = subprocess.run(
        [sys.executable, str(classifier_path), "--config", str(config_path)],
        capture_output=True,
        text=True,
        timeout=30,
        env=env,
    )
    events = []
    for line in completed.stdout.splitlines():
        line = line.strip()
        if line.startswith("{"):
            events.append(json.loads(line))
    return completed, events


class TrustedSenderTests(unittest.TestCase):
    classifier_path = DEFAULT_CLASSIFIER

    @classmethod
    def setUpClass(cls) -> None:
        env_source = os.environ.get("MAIL_CLASSIFIER_SOURCE")
        if env_source:
            cls.classifier_path = Path(env_source)

    def setUp(self) -> None:
        self.tempdir = tempfile.TemporaryDirectory()
        self.workdir = Path(self.tempdir.name)

    def tearDown(self) -> None:
        self.tempdir.cleanup()

    def test_trusted_routing_skips_model_and_drafts(self) -> None:
        imap = MockImapServer()
        state = MockHttpState()
        http_server, base_url = start_http(state)
        self.addCleanup(imap.close)
        self.addCleanup(http_server.shutdown)
        self.addCleanup(http_server.server_close)
        env_file = self.workdir / "trusted.env"
        env_file.write_text(
            "\n".join(
                [
                    "MAIL_TRUSTED_SERVICE_SENDERS=service.example.test,exact-service@example.invalid",
                    "MAIL_TRUSTED_CUSTOMER_SENDERS=static-customer@example.invalid",
                    f"AUTHENTIK_API_URL={base_url}/authentik",
                    "AUTHENTIK_API_TOKEN=synthetic-token",
                    "AUTHENTIK_CLIENT_GROUP=autopersist-clients",
                ]
            )
            + "\n"
        )
        imap.add_mailbox(
            "INBOX",
            [
                synthetic_message(
                    "billing@mail.service.example.test", "Dienst subdomein"
                ),
                synthetic_message(
                    "exact-service@example.invalid", "Dienst exact"
                ),
                synthetic_message("customer@example.invalid", "Klant authentik"),
                synthetic_message(
                    "static-customer@example.invalid", "Klant statisch"
                ),
                synthetic_message("stranger@untrusted.example", "Persoonlijk"),
                synthetic_message("phishing@untrusted.example", "Verdacht"),
            ],
        )
        config = classifier_config(env_file, base_url)
        completed, events = run_classifier(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(
            completed.returncode, 0, completed.stderr + completed.stdout
        )
        counts = imap.mailbox_counts()
        self.assertEqual(counts.get("INBOX"), 0)
        self.assertEqual(counts.get("Sorted/Services"), 2)
        self.assertEqual(counts.get("Sorted/Customers"), 2)
        self.assertEqual(counts.get("Sorted/Personal"), 1)
        self.assertEqual(counts.get("Junk"), 1)
        self.assertEqual(counts.get("Drafts/Classifier Feedback"), 2)
        self.assertEqual(counts.get("Drafts/Classifier Replies"), 1)
        moved = [(uid, dest) for _source, uid, dest in imap.moves]
        self.assertIn(("1", "Sorted/Services"), moved)
        self.assertIn(("2", "Sorted/Services"), moved)
        self.assertIn(("3", "Sorted/Customers"), moved)
        self.assertIn(("4", "Sorted/Customers"), moved)
        # Trusted mail never reaches Ollama; untrusted personal runs safety+classify,
        # and the phishing message is stopped by the safety scan alone.
        self.assertEqual(len(state.generate_requests), 3)
        instructions = [
            json.loads(request["prompt"])["instruction"]
            for request in state.generate_requests
        ]
        self.assertIn("Security scan of an untrusted email", instructions[0])
        self.assertIn("Classify this email", instructions[1])
        self.assertIn("Security scan of an untrusted email", instructions[2])
        self.assertTrue(
            any(
                "phishing@untrusted.example" in request["prompt"]
                for request in state.generate_requests
            )
        )
        self.assertFalse(
            any(
                "service.example.test" in request["prompt"]
                for request in state.generate_requests
            )
        )
        self.assertFalse(
            any(
                "customer@example.invalid" in request["prompt"]
                for request in state.generate_requests
            )
        )
        self.assertTrue(
            any("/core/groups/" in path for path in state.authentik_requests)
        )
        self.assertTrue(
            any("/core/users/" in path for path in state.authentik_requests)
        )
        self.assertEqual(
            [mailbox for mailbox, _ in imap.appends],
            [
                "Drafts/Classifier Feedback",
                "Drafts/Classifier Replies",
                "Drafts/Classifier Feedback",
            ],
        )
        draft_text = b"\n".join(
            raw for _, raw in imap.appends
        ).decode("utf-8", errors="replace")
        self.assertIn("stranger@untrusted.example", draft_text)
        self.assertNotIn("service.example.test", draft_text)
        self.assertNotIn("customer@example.invalid", draft_text)
        event_names = [event.get("event") for event in events]
        self.assertIn("trusted_moved", event_names)
        self.assertIn("moved", event_names)

    def test_junk_rescue_only_moves_trusted_senders(self) -> None:
        imap = MockImapServer()
        state = MockHttpState()
        http_server, base_url = start_http(state)
        self.addCleanup(imap.close)
        self.addCleanup(http_server.shutdown)
        self.addCleanup(http_server.server_close)
        env_file = self.workdir / "trusted.env"
        env_file.write_text(
            "MAIL_TRUSTED_SERVICE_SENDERS=service.example.test\n"
            "MAIL_TRUSTED_CUSTOMER_SENDERS=customer@example.invalid\n"
        )
        trusted_junk = synthetic_message(
            "billing@service.example.test", "Factuur"
        )
        non_trusted_junk = synthetic_message(
            "stranger@untrusted.example", "Ongewenst"
        )
        trusted_customer_junk = synthetic_message(
            "customer@example.invalid", "Klant"
        )
        imap.add_mailbox("INBOX", [])
        imap.add_mailbox(
            "Junk", [trusted_junk, non_trusted_junk, trusted_customer_junk]
        )
        config = classifier_config(env_file, base_url)
        completed, events = run_classifier(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(
            completed.returncode, 0, completed.stderr + completed.stdout
        )
        counts = imap.mailbox_counts()
        self.assertEqual(counts.get("Sorted/Services"), 1)
        self.assertEqual(counts.get("Sorted/Customers"), 1)
        self.assertEqual(counts.get("Junk"), 1)
        with imap.lock:
            remaining = [item["raw"] for item in imap.mailboxes["Junk"]]
        self.assertEqual(remaining, [non_trusted_junk])
        self.assertEqual(
            sorted(dest for _source, _uid, dest in imap.moves),
            ["Sorted/Customers", "Sorted/Services"],
        )
        self.assertEqual(state.generate_requests, [])
        self.assertEqual(imap.appends, [])
        self.assertIn(
            "trusted_rescued", [event.get("event") for event in events]
        )

    def test_dry_run_never_moves_or_creates_folders(self) -> None:
        imap = MockImapServer()
        state = MockHttpState()
        http_server, base_url = start_http(state)
        self.addCleanup(imap.close)
        self.addCleanup(http_server.shutdown)
        self.addCleanup(http_server.server_close)
        env_file = self.workdir / "trusted.env"
        env_file.write_text(
            "MAIL_TRUSTED_SERVICE_SENDERS=service.example.test\n"
        )
        inbox_message = synthetic_message(
            "billing@service.example.test", "Factuur"
        )
        junk_message = synthetic_message(
            "billing@service.example.test", "Herstel"
        )
        imap.add_mailbox("INBOX", [inbox_message])
        imap.add_mailbox("Junk", [junk_message])
        config = classifier_config(env_file, base_url, dry_run=True)
        completed, events = run_classifier(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(
            completed.returncode, 0, completed.stderr + completed.stdout
        )
        self.assertEqual(imap.moves, [])
        self.assertEqual(imap.created, [])
        self.assertEqual(imap.subscriptions, set())
        self.assertEqual(imap.mailbox_counts().get("INBOX"), 1)
        self.assertEqual(imap.mailbox_counts().get("Junk"), 1)
        self.assertEqual(state.generate_requests, [])
        event_names = [event.get("event") for event in events]
        self.assertIn("trusted_dry_run", event_names)
        self.assertIn("trusted_rescue_dry_run", event_names)
        self.assertNotIn("trusted_moved", event_names)
        self.assertNotIn("trusted_rescued", event_names)

    def test_authentik_configuration_failures_fail_closed(self) -> None:
        imap = MockImapServer()
        state = MockHttpState()
        http_server, base_url = start_http(state)
        self.addCleanup(imap.close)
        self.addCleanup(http_server.shutdown)
        self.addCleanup(http_server.server_close)
        cases = [
            (
                "missing_token",
                f"AUTHENTIK_API_URL={base_url}/authentik\n",
                200,
            ),
            (
                "missing_url",
                "AUTHENTIK_API_TOKEN=synthetic-token\n",
                200,
            ),
            (
                "http_failure",
                f"AUTHENTIK_API_URL={base_url}/authentik\n"
                "AUTHENTIK_API_TOKEN=synthetic-token\n",
                500,
            ),
            (
                "missing_group",
                f"AUTHENTIK_API_URL={base_url}/authentik\n"
                "AUTHENTIK_API_TOKEN=synthetic-token\n",
                200,
            ),
        ]
        for name, env_contents, status_code in cases:
            with self.subTest(name=name):
                state.authentik_status = status_code
                state.authentik_group_pk = (
                    "group-1" if name != "missing_group" else ""
                )
                env_file = self.workdir / f"{name}.env"
                env_file.write_text(env_contents)
                config = classifier_config(env_file, base_url)
                before = imap.connections
                completed, events = run_classifier(
                    self.classifier_path, config, imap, self.workdir
                )
                self.assertEqual(completed.returncode, 1, name)
                self.assertEqual(imap.connections, before, name)
                self.assertIn(
                    "trusted_senders_failed",
                    [event.get("event") for event in events],
                    name,
                )
                self.assertNotIn(
                    "account_started",
                    [event.get("event") for event in events],
                    name,
                )


if __name__ == "__main__":
    unittest.main(verbosity=2)
