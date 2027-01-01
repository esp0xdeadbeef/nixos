#!/usr/bin/env python3
"""Deterministic per-domain/per-sender mail sorting rules.

The rules live in the private portal database, never in repository plaintext.
This module is the single contract used by the authenticated private WebUI and
the move-only mailbox classifier: validation, precedence and application.
"""

from __future__ import annotations

import re
from typing import Any

DESTINATION_TOKENS = frozenset({"inbox", "sorted", "trash", "junk"})
SORTED_FOLDER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ._-]{0,63}$")


def validate_domain(value: str) -> str:
    pattern = value.strip().lower().lstrip("@.")
    if not pattern or len(pattern) > 253 or "@" in pattern or "/" in pattern:
        raise ValueError("invalid domain pattern")
    if not re.fullmatch(r"[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?", pattern):
        raise ValueError("invalid domain pattern")
    return pattern


def validate_sender(value: str) -> str:
    pattern = value.strip().lower()
    if not pattern or len(pattern) > 320:
        raise ValueError("invalid sender pattern")
    if "@" in pattern:
        local, separator, domain = pattern.rpartition("@")
        if not separator or not local or not domain:
            raise ValueError("invalid sender pattern")
        if not re.fullmatch(r"[a-z0-9._%+-]+", local):
            raise ValueError("invalid sender local-part")
        return f"{local}@{validate_domain(domain)}"
    return validate_domain(pattern)


def validate_subject(value: str) -> str:
    pattern = " ".join(value.strip().lower().split())
    if not pattern or len(pattern) > 200:
        raise ValueError("invalid subject pattern")
    if not re.fullmatch(r"[a-z0-9 _.:,/+()'-]+", pattern):
        raise ValueError("invalid subject pattern")
    return pattern


def validate_destination(
    destination: str, sorted_folder: str = "", destination_map: dict[str, str] | None = None
) -> tuple[str, str]:
    """Validate a destination the operator chose in the WebUI.

    Returns ``(kind, folder)`` where ``kind`` is one of the four tokens. For
    ``sorted`` the folder defaults to the classifier's configured folder for the
    label; otherwise a fixed ``Sorted/<Folder>`` child is required.
    """
    token = (destination or "").strip().lower()
    folder = (sorted_folder or "").strip()
    if token == "sorted" and destination_map and not folder:
        folder = destination_map.get("sorted", "Sorted/Other")
        if folder.startswith("Sorted/"):
            folder = folder[len("Sorted/") :]
    elif token not in DESTINATION_TOKENS:
        raise ValueError("unsupported destination")
    if token == "sorted":
        if folder.startswith("Sorted/"):
            folder = folder[len("Sorted/") :]
        if not folder or not SORTED_FOLDER_RE.fullmatch(folder):
            raise ValueError("sorted destination requires a valid folder name")
        return token, folder
    return token, ""


def validate_confidence(value: Any) -> float:
    if value in (None, ""):
        return 0.0
    try:
        confidence = float(value)
    except (TypeError, ValueError) as error:
        raise ValueError("confidence must be a number between 0 and 1") from error
    if not 0 <= confidence <= 1:
        raise ValueError("confidence must be a number between 0 and 1")
    return confidence


def validate_note(value: Any) -> str:
    note = " ".join(str(value or "").split())
    if len(note) > 500:
        raise ValueError("note must be at most 500 characters")
    return note


def validate_priority(value: Any) -> int:
    try:
        priority = int(value or 0)
    except (TypeError, ValueError) as error:
        raise ValueError("priority must be an integer") from error
    if not 0 <= priority <= 1000:
        raise ValueError("priority must be between 0 and 1000")
    return priority


def _domain_matches(domain: str, pattern: str) -> bool:
    return domain == pattern or domain.endswith("." + pattern)


def rule_matches(rule: dict[str, Any], sender: str, subject: str) -> bool:
    """Every non-empty selector on a rule must match the message."""
    candidate = sender.strip().lower()
    subject_value = subject.strip().lower()
    local, separator, domain = candidate.rpartition("@")
    if not separator or not local or not domain:
        return False
    domain_pattern = str(rule.get("domain") or "").strip().lower()
    sender_pattern = str(rule.get("sender") or "").strip().lower()
    subject_pattern = str(rule.get("subject") or "").strip().lower()
    if not (domain_pattern or sender_pattern or subject_pattern):
        return False
    if domain_pattern and not _domain_matches(domain, domain_pattern):
        return False
    if sender_pattern:
        if "@" in sender_pattern:
            if candidate != sender_pattern:
                return False
        elif not _domain_matches(domain, sender_pattern):
            return False
    if subject_pattern and subject_pattern not in subject_value:
        return False
    return True


def rule_specificity(rule: dict[str, Any]) -> tuple:
    """Higher tuple wins: priority, explicit override, selector count, age.
    """
    selectors = sum(
        1
        for key in ("domain", "sender", "subject")
        if str(rule.get(key) or "").strip()
    )
    return (
        int(rule.get("priority") or 0),
        1 if rule.get("override") else 0,
        1 if str(rule.get("sender") or "").strip() else 0,
        selectors,
        -int(rule.get("id") or 0),
    )


def select_rule(
    rules: list[dict[str, Any]], sender: str, subject: str
) -> dict[str, Any] | None:
    """Highest-precedence matching active rule, or None."""
    matching = [
        rule
        for rule in rules
        if rule.get("enabled", True) and rule_matches(rule, sender, subject)
    ]
    if not matching:
        return None
    return max(matching, key=rule_specificity)


def rule_destination_path(
    rule: dict[str, Any],
    source: str,
    destination_map: dict[str, str],
) -> str:
    """Resolve a rule's destination to an absolute mailbox path for ``source``.
    """
    kind = str(rule.get("destination") or "").strip().lower()
    folder = str(rule.get("sorted_folder") or "").strip()
    if kind == "inbox":
        return source
    if kind == "trash":
        relative = "Trash"
    elif kind == "junk":
        relative = "Junk"
    elif kind == "sorted":
        if not folder or not SORTED_FOLDER_RE.fullmatch(folder):
            raise ValueError("sorted destination requires a valid folder name")
        relative = f"Sorted/{folder}"
    else:
        label_map = {k: v for k, v in destination_map.items() if k != "review"}
        relative = label_map.get(kind)
        if not relative:
            raise ValueError("unsupported rule destination")
    if source == "INBOX":
        return relative
    return f"{source}/{relative}"


def self_test() -> None:
    assert validate_domain("Example.COM") == "example.com"
    assert validate_domain("@mail.example.test") == "mail.example.test"
    for bad in ("", "bad domain", "a@b.test", "x/y"):
        try:
            validate_domain(bad)
        except ValueError:
            pass
        else:
            raise AssertionError(f"domain {bad!r} must be rejected")
    assert validate_sender("Alerts@Example.Test") == "alerts@example.test"
    assert validate_sender("example.test") == "example.test"
    for bad in ("", "@example.test", "a b@example.test"):
        try:
            validate_sender(bad)
        except ValueError:
            pass
        else:
            raise AssertionError(f"sender {bad!r} must be rejected")
    assert validate_subject("  Invoice  Q1 ") == "invoice q1"
    try:
        validate_subject("bad<script>")
    except ValueError:
        pass
    else:
        raise AssertionError("subject with markup must be rejected")
    assert validate_destination("sorted", "Invoices") == ("sorted", "Invoices")
    assert validate_destination("trash", "") == ("trash", "")
    assert validate_destination("sorted", "Sorted/Bills") == ("sorted", "Bills")
    for bad in ("", "evil", "sorted"):
        try:
            validate_destination(bad, "")
        except ValueError:
            pass
        else:
            raise AssertionError(f"destination {bad!r} must be rejected")
    assert validate_confidence("0.5") == 0.5
    try:
        validate_confidence("1.5")
    except ValueError:
        pass
    else:
        raise AssertionError("confidence out of range must be rejected")

    rule_domain = {
        "id": 1,
        "domain": "example.test",
        "destination": "sorted",
        "sorted_folder": "Invoices",
        "priority": 10,
        "override": False,
        "enabled": True,
    }
    rule_sender = {
        "id": 2,
        "sender": "billing@example.test",
        "destination": "trash",
        "priority": 10,
        "override": False,
        "enabled": True,
    }
    assert rule_matches(rule_domain, "anyone@example.test", "hello")
    assert rule_matches(rule_domain, "anyone@sub.example.test", "hello")
    assert not rule_matches(rule_domain, "anyone@evil-example.test", "hello")
    assert rule_matches(rule_sender, "billing@example.test", "x")
    assert not rule_matches(rule_sender, "other@example.test", "x")

    picked = select_rule([rule_domain, rule_sender], "billing@example.test", "x")
    assert picked == rule_sender, picked
    disabled = dict(rule_sender, enabled=False)
    assert select_rule([rule_domain, disabled], "billing@example.test", "x") == rule_domain

    assert rule_destination_path(rule_domain, "INBOX", {"sorted": "Sorted/Other"}) == "Sorted/Invoices"
    assert rule_destination_path(rule_domain, "s/alice", {"sorted": "Sorted/Other"}) == "s/alice/Sorted/Invoices"
    assert rule_destination_path(rule_sender, "INBOX", {}) == "Trash"
    assert rule_destination_path(
        dict(rule_domain, destination="inbox"), "s/alice", {}
    ) == "s/alice"


if __name__ == "__main__":
    self_test()
    print("rules self-test passed")
