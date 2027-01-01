#!/usr/bin/env python3
"""Hermetic mail sorting rule tests for the move-only classifier.

The rules live in a temporary SQLite database laid out like the private portal
database; no real mailbox, model or portal is touched.
"""

import json
import os
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rules  # noqa: E402
import test_trusted_senders as harness  # noqa: E402

DEFAULT_RULES_SCHEMA = """
CREATE TABLE mail_rules (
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
"""


def make_rules_db(path: Path, rows: list[dict]) -> None:
    connection = sqlite3.connect(str(path))
    connection.executescript(DEFAULT_RULES_SCHEMA)
    for row in rows:
        connection.execute(
            "INSERT INTO mail_rules(domain, sender, subject, destination, "
            "sorted_folder, priority, override, confidence, note, version, "
            "enabled, created_at, updated_at, updated_by) "
            "VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (
                row.get("domain"),
                row.get("sender"),
                row.get("subject"),
                row["destination"],
                row.get("sorted_folder"),
                row.get("priority", 0),
                int(bool(row.get("override"))),
                row.get("confidence", 0.0),
                row.get("note", ""),
                row.get("version", 1),
                int(row.get("enabled", True)),
                0,
                0,
                "role:operator",
            ),
        )
    connection.commit()
    connection.close()


class RuleTests(unittest.TestCase):
    classifier_path = harness.DEFAULT_CLASSIFIER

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

    def _run(self, rows: list[dict], messages: list[bytes]):
        imap = harness.MockImapServer()
        state = harness.MockHttpState()
        http_server, base_url = harness.start_http(state)
        self.addCleanup(imap.close)
        self.addCleanup(http_server.shutdown)
        self.addCleanup(http_server.server_close)
        env_file = self.workdir / "trusted.env"
        env_file.write_text("")
        rules_db = self.workdir / "portal.db"
        make_rules_db(rules_db, rows)
        imap.add_mailbox("INBOX", messages)
        config = harness.classifier_config(env_file, base_url)
        config["rulesDbPath"] = str(rules_db)
        completed, events = harness.run_classifier(
            self.classifier_path, config, imap, self.workdir
        )
        return imap, state, completed, events

    def test_override_rule_moves_by_sender_beating_model(self) -> None:
        imap, state, completed, events = self._run(
            [
                {
                    "sender": "vip@customer.example.test",
                    "destination": "sorted",
                    "sorted_folder": "VIP",
                    "priority": 10,
                    "override": True,
                }
            ],
            [
                harness.synthetic_message(
                    "vip@customer.example.test", "Belangrijk"
                )
            ],
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("Sorted/VIP"), 1)
        self.assertEqual(imap.mailbox_counts().get("INBOX"), 0)
        self.assertIn("rule_moved", [e.get("event") for e in events])
        # The model was never consulted for the overridden message.
        self.assertEqual(state.generate_requests, [])

    def test_domain_rule_ignores_unrelated_domain(self) -> None:
        imap, _state, completed, _events = self._run(
            [
                {
                    "domain": "example.test",
                    "destination": "junk",
                    "priority": 10,
                    "override": True,
                }
            ],
            [
                harness.synthetic_message("a@example.test", "Een"),
                harness.synthetic_message("b@unrelated.example", "Twee"),
            ],
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("Junk"), 1)
        self.assertEqual(imap.mailbox_counts().get("Sorted/Personal"), 1)

    def test_inbox_rule_keeps_message_without_move(self) -> None:
        imap, _state, completed, events = self._run(
            [
                {
                    "sender": "friend@example.test",
                    "destination": "inbox",
                    "priority": 10,
                    "override": True,
                }
            ],
            [harness.synthetic_message("friend@example.test", "Hallo")],
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("INBOX"), 1)
        self.assertEqual(imap.moves, [])
        self.assertIn("rule_kept_in_inbox", [e.get("event") for e in events])

    def test_non_override_rule_loses_to_confident_model(self) -> None:
        # confidence 0.0: model label ("personal" with confidence 0.95) wins.
        imap, _state, completed, _events = self._run(
            [
                {
                    "sender": "someone@example.test",
                    "destination": "trash",
                    "priority": 10,
                    "override": False,
                }
            ],
            [harness.synthetic_message("someone@example.test", "Hallo")],
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("Sorted/Personal"), 1)
        self.assertEqual(imap.mailbox_counts().get("Trash", 0), 0)

    def test_non_override_rule_beats_low_confidence_model(self) -> None:
        # A rule at priority 999 outranks the model confidence 0.95 (950<999).
        imap, _state, completed, events = self._run(
            [
                {
                    "sender": "lowconf@example.test",
                    "destination": "trash",
                    "priority": 999,
                    "override": False,
                }
            ],
            [harness.synthetic_message("lowconf@example.test", "Hallo")],
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        self.assertEqual(imap.mailbox_counts().get("Trash"), 1)
        self.assertEqual(imap.mailbox_counts().get("Sorted/Personal", 0), 0)
        self.assertIn("rule_moved", [e.get("event") for e in events])

    def test_operator_rule_is_fed_to_analyzer_context(self) -> None:
        # Non-override rule: the message still goes through the model, and the
        # rule is present as context in the classify prompt.
        imap, state, completed, _events = self._run(
            [
                {
                    "sender": "someone@example.test",
                    "destination": "sorted",
                    "sorted_folder": "Newsletters",
                    "priority": 10,
                    "override": False,
                    "note": "operator newsletter hint",
                }
            ],
            [harness.synthetic_message("someone@example.test", "Hallo")],
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        classify_prompts = [
            json.loads(request["prompt"])
            for request in state.generate_requests
            if "operator_rule" in json.loads(request["prompt"])
        ]
        self.assertTrue(classify_prompts, "classify prompt must carry operator_rule")
        hint = classify_prompts[0]["operator_rule"]
        self.assertEqual(hint["destination"], "sorted")
        self.assertEqual(hint["folder"], "Newsletters")
        self.assertEqual(hint["note"], "operator newsletter hint")

    def test_most_specific_rule_wins(self) -> None:
        selected = rules.select_rule(
            [
                {"id": 1, "domain": "example.test", "destination": "junk",
                 "priority": 10, "enabled": True},
                {"id": 2, "sender": "billing@example.test", "destination": "trash",
                 "priority": 10, "enabled": True},
            ],
            "billing@example.test",
            "x",
        )
        self.assertEqual(selected["id"], 2)

    def test_audit_does_not_expose_message_identity(self) -> None:
        imap, _state, completed, events = self._run(
            [
                {
                    "domain": "example.test",
                    "destination": "sorted",
                    "sorted_folder": "Invoices",
                    "priority": 10,
                    "override": True,
                }
            ],
            [harness.synthetic_message("billing@example.test", "Factuur 42")],
        )
        self.assertEqual(completed.returncode, 0, completed.stderr + completed.stdout)
        serialized = json.dumps(events)
        self.assertNotIn("billing@example.test", serialized)
        self.assertNotIn("Factuur 42", serialized)
        self.assertEqual(
            rules.rule_destination_path(
                {"destination": "sorted", "sorted_folder": "Invoices"}, "INBOX", {}
            ),
            "Sorted/Invoices",
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
