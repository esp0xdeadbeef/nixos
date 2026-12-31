#!/usr/bin/env python3
"""Hermetic recovery, privacy and Trash-first tests for the mail classifier.

Uses only synthetic addresses/domains, the local TLS mock IMAP server and the
local mock HTTP (Ollama) server from test_trusted_senders.py. No real mailbox,
model, SMTP server or credential is touched.
"""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rules  # noqa: E402
import test_trusted_senders as harness  # noqa: E402

DEFAULT_CLASSIFIER = harness.DEFAULT_CLASSIFIER


def run_with_config(
    classifier_path: Path,
    config: dict,
    imap: harness.MockImapServer,
    workdir: Path,
) -> tuple:
    # Each call rewrites config.json in its own subdirectory so a multi-run
    # poison test keeps distinct state files.
    return harness.run_classifier(classifier_path, config, imap, workdir)


class RecoveryTests(unittest.TestCase):
    classifier_path = DEFAULT_CLASSIFIER

    @classmethod
    def setUpClass(cls) -> None:
        env_source = os.environ.get("MAIL_CLASSIFIER_SOURCE")
        if env_source:
            cls.classifier_path = Path(env_source)

    def setUp(self) -> None:
        self.tempdir = tempfile.TemporaryDirectory()
        self.workdir = Path(self.tempdir.name)
        self.env_file = self.workdir / "trusted.env"
        self.env_file.write_text("")
        self.state_file = self.workdir / "poison-state.json"

    def tearDown(self) -> None:
        self.tempdir.cleanup()

    def _start(self) -> tuple:
        imap = harness.MockImapServer()
        state = harness.MockHttpState()
        server, base_url = harness.start_http(state)
        self.addCleanup(imap.close)
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        return imap, state, base_url

    def test_model_json_error_is_bounded_and_quarantined(self) -> None:
        imap, state, base_url = self._start()
        poison = harness.synthetic_message(
            "poison@untrusted.example", "Kapot", "x"
        )
        healthy = harness.synthetic_message(
            "healthy@untrusted.example", "Gezond", "y"
        )
        imap.add_mailbox("INBOX", [poison, healthy])
        state.failures = {"poison@untrusted.example": "json_decode"}
        config = harness.classifier_config(
            self.env_file, base_url, state_file=self.state_file
        )
        # First run: the poison message is not quarantined yet (retry 1), so
        # the account keeps going and the healthy message is processed.
        completed, events = run_with_config(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        counts = imap.mailbox_counts()
        self.assertEqual(counts.get("Sorted/Personal"), 1)
        self.assertEqual(counts.get("Quarantine", 0), 0)
        self.assertIn(
            "message_retry_scheduled", [e.get("event") for e in events]
        )
        persisted = json.loads(self.state_file.read_text())
        self.assertEqual(len(persisted), 1)

        # Runs 2 and 3 repeat the poison message; after the budget is spent
        # (poisonMaxAttempts=3) it is moved to quarantine and the account is
        # healthy again.
        for _ in range(2):
            completed, events = run_with_config(
                self.classifier_path, config, imap, self.workdir
            )
            self.assertEqual(completed.returncode, 0)
        self.assertEqual(imap.mailbox_counts().get("Quarantine"), 1)
        self.assertEqual(imap.mailbox_counts().get("INBOX"), 0)
        self.assertIn("message_quarantined", [e.get("event") for e in events])
        # The persisted failure state is cleared once quarantined.
        self.assertEqual(json.loads(self.state_file.read_text()), {})

    def test_healthy_mail_after_failed_message(self) -> None:
        imap, state, base_url = self._start()
        poison = harness.synthetic_message(
            "poison2@untrusted.example", "Kapot", "x"
        )
        healthy = harness.synthetic_message(
            "healthy2@untrusted.example", "Gezond", "y"
        )
        imap.add_mailbox("INBOX", [poison, healthy])
        state.failures = {"poison2@untrusted.example": "bad_schema"}
        config = harness.classifier_config(
            self.env_file, base_url, state_file=self.state_file
        )
        for _ in range(3):
            completed, events = run_with_config(
                self.classifier_path, config, imap, self.workdir
            )
            self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("Quarantine"), 1)
        self.assertEqual(imap.mailbox_counts().get("Sorted/Personal"), 1)

    def test_model_transport_error_aborts_without_quarantine(self) -> None:
        imap, state, base_url = self._start()
        message = harness.synthetic_message(
            "transport@untrusted.example", "Transport", "z"
        )
        imap.add_mailbox("INBOX", [message])
        # 5xx on the classify call is a model-side failure, not a poison
        # message: the account aborts and the timer retries later.
        state.failures = {"transport@untrusted.example": "500"}
        config = harness.classifier_config(
            self.env_file, base_url, state_file=self.state_file
        )
        completed, events = run_with_config(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(completed.returncode, 1)
        self.assertIn("model_unavailable", [e.get("event") for e in events])
        self.assertEqual(imap.mailbox_counts().get("INBOX"), 1)
        self.assertEqual(imap.mailbox_counts().get("Quarantine", 0), 0)
        self.assertFalse(self.state_file.exists())
        # Once the model recovers the same message is classified normally.
        state.failures = {}
        completed, events = run_with_config(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(completed.returncode, 0)
        self.assertEqual(imap.mailbox_counts().get("Sorted/Personal"), 1)

    def test_logs_never_expose_sender_subject_or_body(self) -> None:
        imap, state, base_url = self._start()
        sender = "secret-sender@untrusted.example"
        subject = "Geheim onderwerp 98765"
        body = "geheime inhoud van het bericht"
        message = harness.synthetic_message(sender, subject, body)
        imap.add_mailbox("INBOX", [message])
        config = harness.classifier_config(
            self.env_file, base_url, state_file=self.state_file
        )
        completed, events = run_with_config(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        serialized = json.dumps(events) + completed.stdout + completed.stderr
        self.assertNotIn(sender, serialized)
        self.assertNotIn(subject, serialized)
        self.assertNotIn(body, serialized)
        # Only opaque ids/labels/confidence/counters may appear.
        for event in events:
            for key in event:
                self.assertNotIn(
                    key,
                    {"sender", "from", "subject", "body", "content", "reason"},
                )

    def test_trash_first_promotes_to_sorted_and_keeps_trash_empty(self) -> None:
        imap, state, base_url = self._start()
        message = harness.synthetic_message(
            "arrival@untrusted.example", "Aankomst", "hallo"
        )
        # The inbound boundary drops new mail in Trash; the classifier finds
        # it there and promotes it to a Sorted folder.
        imap.add_mailbox("Trash", [message])
        imap.add_mailbox("INBOX", [])
        config = harness.classifier_config(
            self.env_file,
            base_url,
            trash_first=True,
            state_file=self.state_file,
        )
        completed, events = run_with_config(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("Sorted/Personal"), 1)
        self.assertEqual(imap.mailbox_counts().get("Trash"), 0)
        self.assertTrue(
            any(
                source == "Trash" and dest == "Sorted/Personal"
                for source, _uid, dest in imap.moves
            )
        )

    def test_trash_first_spam_moves_to_junk_without_leaving_trash(self) -> None:
        imap, state, base_url = self._start()
        spam = harness.synthetic_message(
            "phishing@untrusted.example", "Verdacht", "klik hier"
        )
        imap.add_mailbox("Trash", [spam])
        config = harness.classifier_config(
            self.env_file,
            base_url,
            trash_first=True,
            state_file=self.state_file,
        )
        completed, _events = run_with_config(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("Junk"), 1)
        self.assertEqual(imap.mailbox_counts().get("Trash"), 0)

    def test_false_positive_stays_recoverable_in_trash(self) -> None:
        # Trash-first never expunges or deletes; a message the model files as
        # Junk or a low-confidence review still exists and can be moved back.
        imap, state, base_url = self._start()
        message = harness.synthetic_message(
            "vip@customer.example.test", "Belangrijk", "graag antwoord"
        )
        imap.add_mailbox("Trash", [message])
        state.default_label = "junk"
        state.default_confidence = 0.99
        state.default_reply = False
        config = harness.classifier_config(
            self.env_file,
            base_url,
            trash_first=True,
            state_file=self.state_file,
        )
        completed, _events = run_with_config(
            self.classifier_path, config, imap, self.workdir
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("Junk"), 1)
        self.assertEqual(imap.mailbox_counts().get("Quarantine", 0), 0)
        # Recovery: the operator rule database can restore it to Inbox.
        rule = {
            "sender": "vip@customer.example.test",
            "destination": "inbox",
            "priority": 1000,
            "override": True,
        }
        self.assertIsNotNone(
            rules.select_rule([rule], "vip@customer.example.test", "Belangrijk")
        )

    def test_quarantine_is_recoverable_and_never_expunged(self) -> None:
        imap, state, base_url = self._start()
        poison = harness.synthetic_message(
            "poison3@untrusted.example", "Kapot", "x"
        )
        imap.add_mailbox("INBOX", [poison])
        state.failures = {"poison3@untrusted.example": "json_decode"}
        config = harness.classifier_config(
            self.env_file, base_url, state_file=self.state_file
        )
        for _ in range(3):
            run_with_config(self.classifier_path, config, imap, self.workdir)
        self.assertEqual(imap.mailbox_counts().get("Quarantine"), 1)
        self.assertEqual(imap.mailbox_counts().get("INBOX"), 0)
        # The message still exists (no delete/expunge); its raw bytes are
        # present in the Quarantine mailbox for operator recovery.
        with imap.lock:
            quarantined = imap.mailboxes["Quarantine"]
        self.assertEqual(len(quarantined), 1)
        self.assertIn(b"Kapot", quarantined[0]["raw"])

    def test_no_smtp_bounce_or_relay_in_classifier(self) -> None:
        # The classifier closure is AST-validated against SMTP imports; the
        # hermetic check here confirms the module cannot send mail.
        source = DEFAULT_CLASSIFIER.read_text()
        self.assertNotIn("smtplib", source)
        self.assertNotIn("sendmail", source)
        self.assertNotIn("send_message", source)
        self.assertNotIn("SMTP(", source)


class RuleRecoveryTests(unittest.TestCase):
    def test_trash_rule_destination(self) -> None:
        assert (
            rules.rule_destination_path(
                {"destination": "trash"}, "INBOX", {}
            )
            == "Trash"
        )
        assert (
            rules.rule_destination_path(
                {"destination": "trash"}, "s/alice", {}
            )
            == "s/alice/Trash"
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
