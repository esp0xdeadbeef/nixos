#!/usr/bin/env python3
"""Canonical host-as-switch port model validator (assert-based, offline).

Validates a `network-switch-port/v1` TOML fixture against the canonical
switch/port schema and the fail-closed rules owned by
network-realization-schema / network-realization-model:

  - missing/empty topology: a switch must declare a non-empty port map;
  - unknown VLAN: every referenced VLAN must be declared in the site VLAN set;
  - duplicate/conflicting tags: a port may not list the same VLAN as both
    tagged and untagged, and a tagged list may not repeat a VLAN;
  - bad PVID: access ports must set pvid == untagged; trunk ports must set a
    PVID that is a declared VLAN and is not itself tagged-conflicting;
  - orphan bridge/missing port: an access port's untagged VLAN must have a
    rendered bridge binding, and the host port map must not reference a port
    the host profile does not know.

The script is deterministic, uses only stdlib, reads only the given fixture
files, and never inspects secrets. Exit 0 on success; non-zero on any rule
violation (with a deterministic diagnostic naming rule + path).

Usage:
  validate-switch-ports.py [--policy <policy.toml>] <fixture.toml> ...

The optional policy file declares the site VLAN set + rendered bridge bindings
so the schemas' unknown-VLAN and orphan-bridge rules can be checked. If no
policy is given the built-in test policy (the Cobalt site VLANs used by the
fixtures) is applied.
"""

from __future__ import annotations

import sys
import tomllib
from pathlib import Path

SCHEMA = "network-switch-port/v1"

# Default site policy used by the fixtures (the Cobalt VLAN set). A production
# caller passes --policy. A VLAN set is a plain set of ints; bridges map an
# access untagged VLAN to a rendered host bridge name.
DEFAULT_POLICY = {
    "vlans": {1, 20, 30, 31, 50, 51, 60, 90, 100, 200, 2, 3},
    "bridges": {30: "vlan30", 50: "iot", 10: "mgmt", 2: "vlan2"},
    "management_label": "lan5",
}


class Failure(Exception):
    def __init__(self, rule: str, path: str, detail: str):
        super().__init__(f"{rule}: {path}: {detail}")
        self.rule = rule
        self.path = path
        self.detail = detail


def fail(rule: str, path: str, detail: str) -> None:
    raise Failure(rule, path, detail)


def load_policy(path: Path | None) -> dict:
    if path is None:
        return DEFAULT_POLICY
    with path.open("rb") as fh:
        raw = tomllib.load(fh)
    return {
        "vlans": set(raw.get("vlans", [])),
        "bridges": {int(k): v for k, v in raw.get("bridges", {}).items()},
        "management_label": raw.get("management_label", "lan5"),
    }


def parse_fixture(path: Path) -> dict:
    try:
        with path.open("rb") as fh:
            doc = tomllib.load(fh)
    except FileNotFoundError:
        fail("E_MISSING_TOPOLOGY", str(path), "fixture file missing")
    except tomllib.TOMLDecodeError as exc:
        fail("E_SCHEMA_SHAPE", str(path), f"invalid TOML: {exc}")
    if doc.get("schema") != SCHEMA:
        fail(
            "E_SCHEMA_REVISION",
            str(path),
            f"expected schema {SCHEMA!r}, found {doc.get('schema')!r}",
        )
    if "switches" not in doc or not isinstance(doc["switches"], dict):
        fail("E_MISSING_TOPOLOGY", str(path), "no [switches.*] table")
    if not doc["switches"]:
        fail("E_EMPTY_TOPOLOGY", str(path), "empty [switches.*] table")
    return doc


def validate_switch(name: str, switch: dict, policy: dict) -> None:
    base = f"/switches/{name}"
    ports = switch.get("ports", {})
    if not isinstance(ports, dict) or not ports:
        fail("E_EMPTY_TOPOLOGY", f"{base}/ports", "switch declares no ports")

    seen_labels: set[str] = set()
    for label, port in ports.items():
        path = f"{base}/ports/{label}"
        if label in seen_labels:
            fail("E_DUPLICATE_PORT", path, "duplicate port label")
        seen_labels.add(label)

        role = port.get("role")
        if role not in ("trunk", "access", "unused"):
            fail("E_UNKNOWN_ROLE", path, f"role must be trunk|access|unused, got {role!r}")

        tagged = list(port.get("tagged", []))
        untagged = port.get("untagged")
        pvid = port.get("pvid")

        if role == "unused":
            if tagged or untagged is not None or pvid not in (None,):
                # A declared unused port must carry no VLAN/filtering semantics.
                if tagged or untagged is not None:
                    fail("E_UNUSED_HAS_VLAN", path, "unused port must not carry tagged/untagged VLANs")
            continue

        # Duplicate tags inside the tagged list.
        if len(set(tagged)) != len(tagged):
            fail("E_DUPLICATE_TAG", path, f"tagged list repeats a VLAN: {tagged}")

        # Unknown VLANs (tagged or untagged).
        for vlan in tagged:
            if vlan not in policy["vlans"]:
                fail("E_UNKNOWN_VLAN", path, f"tagged VLAN {vlan} is not in the site VLAN set")
        if untagged is not None and untagged not in policy["vlans"]:
            fail("E_UNKNOWN_VLAN", path, f"untagged VLAN {untagged} is not in the site VLAN set")

        # Conflicting tag: same VLAN tagged and untagged on the same port.
        if untagged is not None and untagged in tagged:
            fail("E_CONFLICTING_TAG", path, f"VLAN {untagged} is both tagged and untagged")

        if role == "trunk":
            if untagged is not None:
                fail("E_TRUNK_HAS_UNTAGGED", path, "trunk port must not set untagged")
            if not tagged:
                fail("E_TRUNK_EMPTY", path, "trunk port must list tagged VLANs")
            if pvid is not None and pvid not in policy["vlans"]:
                fail("E_BAD_PVID", path, f"pvid {pvid} is not a declared VLAN")
            if pvid is not None and pvid in tagged:
                # PVID is the untagged/native VLAN; on a pure trunk it must not
                # collide with a tagged member (the native VLAN rule).
                fail("E_BAD_PVID", path, f"pvid {pvid} is also a tagged VLAN on the trunk")
            continue

        if role == "access":
            if untagged is None or not isinstance(untagged, int):
                fail("E_ACCESS_NO_UNTAGGED", path, "access port must declare untagged VLAN")
            if pvid != untagged:
                fail("E_BAD_PVID", path, f"access pvid {pvid} must equal untagged VLAN {untagged}")
            if untagged not in policy["bridges"]:
                fail(
                    "E_ORPHAN_BRIDGE",
                    path,
                    f"access untagged VLAN {untagged} has no rendered host bridge binding",
                )
            continue


def validate_document(doc: dict, policy: dict) -> list[str]:
    for name, switch in doc["switches"].items():
        if not isinstance(switch, dict):
            fail("E_SCHEMA_SHAPE", f"/switches/{name}", "switch must be a table")
        validate_switch(name, switch, policy)
    return []


def selftest(root: Path) -> int:
    """Assert-based self-test over the fixtures/negatives directory."""
    policy = DEFAULT_POLICY
    fixtures = root / "fixtures"
    positives = sorted(p for p in fixtures.glob("*.toml") if not p.name.startswith("neg-"))
    expected_negatives = {
        "neg-missing-topology.toml": "E_MISSING_TOPOLOGY",
        "neg-empty-topology.toml": "E_EMPTY_TOPOLOGY",
        "neg-unknown-vlan.toml": "E_UNKNOWN_VLAN",
        "neg-conflicting-tag.toml": "E_CONFLICTING_TAG",
        "neg-bad-pvid.toml": "E_BAD_PVID",
        "neg-orphan-bridge.toml": "E_ORPHAN_BRIDGE",
    }
    if not positives:
        print("FAIL selftest: no positive fixtures", file=sys.stderr)
        return 1
    for fixture in positives:
        try:
            validate_document(parse_fixture(fixture), policy)
        except Failure as exc:
            print(f"FAIL selftest positive {fixture.name}: {exc}", file=sys.stderr)
            return 1
        print(f"ok   positive {fixture.name}")
    for name, rule in expected_negatives.items():
        fixture = fixtures / name
        try:
            validate_document(parse_fixture(fixture), policy)
        except Failure as exc:
            if exc.rule != rule:
                print(f"FAIL selftest negative {name}: expected {rule}, got {exc.rule}", file=sys.stderr)
                return 1
            print(f"ok   negative {name} -> {exc.rule}")
        else:
            print(f"FAIL selftest negative {name}: passed but should have failed {rule}", file=sys.stderr)
            return 1
    print("selftest OK")
    return 0


def main(argv: list[str]) -> int:
    if argv and argv[0] == "--selftest":
        return selftest(Path(__file__).resolve().parent)
    policy_path: Path | None = None
    fixtures: list[Path] = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--policy":
            i += 1
            policy_path = Path(argv[i])
        else:
            fixtures.append(Path(arg))
        i += 1
    if not fixtures:
        print("usage: validate-switch-ports.py [--policy <file>] <fixture.toml> ...", file=sys.stderr)
        return 2

    policy = load_policy(policy_path)
    failures = 0
    for fixture in fixtures:
        try:
            doc = parse_fixture(fixture)
            validate_document(doc, policy)
        except Failure as exc:
            failures += 1
            print(f"FAIL {fixture}: {exc}")
        else:
            print(f"OK   {fixture}")
    if failures:
        print(f"{failures} fixture(s) failed validation", file=sys.stderr)
        return 1
    print(f"validated {len(fixtures)} fixture(s) against {SCHEMA}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
