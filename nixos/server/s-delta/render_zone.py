#!/usr/bin/env python3
"""Render a zone file from the DNS inventory in SOPS.

`docs/dns-requirements.md` R4.3 asks for the zone data of this host to be
*generated from the inventory in this repository* instead of copied from the
provider's answers. This is that generator, and it is deliberately the only
place where a zone file is produced: the inventory is the source, the file is a
projection, and nothing rewrites a served zone in place.

The inventory is one JSON document (encrypted at rest), because a zone is a set
of records and not a text blob: entries can be validated, counted and compared
against what the provider answers, which is what R5 needs while the delegation
still points elsewhere.

    {
      "zones": {
        "<zone name>": {
          "soa": {
            "mname": "...", "rname": "...", "serial": 1,
            "refresh": 10800, "retry": 3600, "expire": 1209600, "minimum": 86400
          },
          "records": [
            ["@", 3600, "NS", "..."],
            ["www", 300, "CNAME", "..."]
          ]
        }
      }
    }

Rules, all of them enforced rather than assumed:

* `@` is the apex, every other owner is relative to the zone and must be inside
  it -- an absolute owner that lands outside would put a record in a zone we do
  not serve.
* DNSSEC material (`RRSIG`, `DNSKEY`, `NSEC`, `NSEC3`, `NSEC3PARAM`) is rejected
  here. knot is the signer (`dnssec-signing: on`); a signature in the inventory
  would be served instead of knot's own and would make `keymgr ... ds`
  describe a key the zone does not use.
* `SOA` is built from `soa`, not from `records`, so the serial lives in exactly
  one place.
* output is deterministic (owner, then a fixed type order, then rdata), so a
  changed inventory is the only reason the file changes.
"""

from __future__ import annotations

import argparse
import json
import sys

DNSSEC_TYPES = {"RRSIG", "DNSKEY", "NSEC", "NSEC3", "NSEC3PARAM"}
# Order that makes the rendered file stable and reviewable.
TYPE_ORDER = ["SOA", "NS", "A", "AAAA", "CNAME", "MX", "TXT", "CAA", "SRV", "TLSA"]
SOA_FIELDS = ("mname", "rname", "serial", "refresh", "retry", "expire", "minimum")


class InventoryError(Exception):
    """The inventory cannot produce a servable zone: fix the data, not the file."""


def normalise_owner(zone: str, owner: str) -> str:
    """Return the absolute owner name, refusing anything outside the zone."""
    zone = zone.rstrip(".").lower()
    if owner in ("@", "", "."):
        return zone + "."
    relative = owner.rstrip(".")
    if relative.lower().endswith("." + zone):
        raise InventoryError(
            f"{zone}: owner {owner!r} is already absolute -- write it relative to the zone"
        )
    absolute = f"{relative}.{zone}"
    if relative.startswith(".") or ".." in relative:
        raise InventoryError(f"{zone}: malformed owner {owner!r}")
    return absolute.lower() + "."


def sort_key(record: list) -> tuple:
    owner, _ttl, rtype, rdata = record
    rank = TYPE_ORDER.index(rtype) if rtype in TYPE_ORDER else len(TYPE_ORDER)
    # The apex has no label to sort by, so it is placed before every subdomain
    # and the wildcard rather than after them by ASCII accident.
    return ("", rank, rtype, rdata) if owner == ZONE_APEX[0] else (owner, rank, rtype, rdata)


# Set by `render` before sorting: the apex FQDN belongs first in the file.
ZONE_APEX = ["."]


def validate(zone: str, data: dict) -> tuple[dict, list[list]]:
    """Check everything the renderer assumes, so rendering cannot half-work."""
    if not zone or zone != zone.strip() or " " in zone:
        raise InventoryError(f"invalid zone name {zone!r}")
    soa = data.get("soa")
    if not isinstance(soa, dict):
        raise InventoryError(f"{zone}: no soa object -- a zone without an SOA is not a zone")
    missing = [field for field in SOA_FIELDS if field not in soa]
    if missing:
        raise InventoryError(f"{zone}: soa is missing {', '.join(missing)}")

    raw_records = data.get("records")
    if not isinstance(raw_records, list) or not raw_records:
        raise InventoryError(f"{zone}: no records")

    records: list[list] = []
    for entry in raw_records:
        if not isinstance(entry, list) or len(entry) != 4:
            raise InventoryError(f"{zone}: record {entry!r} is not [owner, ttl, type, rdata]")
        owner, ttl, rtype, rdata = entry
        rtype = str(rtype).upper()
        if rtype in DNSSEC_TYPES:
            raise InventoryError(
                f"{zone}: {rtype} at {owner!r} -- knot signs this zone; a stored "
                "signature would replace knot's own and invalidate the DS"
            )
        if rtype == "SOA":
            raise InventoryError(f"{zone}: SOA at {owner!r} -- declared in `soa`, not in `records`")
        if not isinstance(ttl, int) or ttl < 0:
            raise InventoryError(f"{zone}: {owner} {rtype} has a non-numeric ttl {ttl!r}")
        if not isinstance(rdata, str) or not rdata.strip():
            raise InventoryError(f"{zone}: {owner} {rtype} has empty rdata")
        records.append([normalise_owner(zone, owner), ttl, rtype, " ".join(rdata.split())])

    owners = {record[0] for record in records}
    if zone.rstrip(".").lower() + "." not in owners or not any(
        record[2] == "NS" for record in records
    ):
        raise InventoryError(f"{zone}: the apex must carry NS records")
    if any(record[2] == "CNAME" for record in records):
        cname_owners = {record[0] for record in records if record[2] == "CNAME"}
        conflicts = sorted(
            f"{owner} {rtype}"
            for owner, _ttl, rtype, _rdata in records
            if owner in cname_owners and rtype != "CNAME"
        )
        if conflicts:
            raise InventoryError(
                f"{zone}: CNAME cannot share an owner with other data ({', '.join(conflicts)})"
            )
    return soa, records


def render(zone: str, data: dict) -> str:
    """Render one zone as a deterministic master file."""
    soa, records = validate(zone, data)
    zone_name = zone.rstrip(".").lower()
    soa_rdata = " ".join(
        [
            soa["mname"],
            soa["rname"],
            str(soa["serial"]),
            str(soa["refresh"]),
            str(soa["retry"]),
            str(soa["expire"]),
            str(soa["minimum"]),
        ]
    )
    soa_ttl = soa.get("ttl", 3600)
    lines = [
        f"; zone {zone_name} -- rendered from the inventory by render_zone.py",
        "; do not edit: change the inventory, knot signs what this produces",
        f"$ORIGIN {zone_name}.",
        f"$TTL {soa_ttl}",
        "",
    ]
    apex = zone_name + "."
    ZONE_APEX[0] = apex
    ordered = sorted(records, key=sort_key)
    lines.append(f"{apex}\t{soa_ttl}\tIN\tSOA\t{soa_rdata}")
    for owner, ttl, rtype, rdata in ordered:
        lines.append(f"{owner}\t{ttl}\tIN\t{rtype}\t{rdata}")
    lines.append("")
    return "\n".join(lines)


def load(path: str) -> dict:
    with open(path, encoding="utf-8") as handle:
        try:
            return json.load(handle)
        except json.JSONDecodeError as exc:
            raise InventoryError(f"{path}: not JSON: {exc}") from exc


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--inventory", required=True, help="inventory JSON (decrypted)")
    parser.add_argument("--zone")
    parser.add_argument(
        "--list",
        action="store_true",
        help="print the inventory's zone names (one per line) and exit",
    )
    parser.add_argument(
        "--records",
        action="store_true",
        help="print `owner<TAB>type<TAB>rdata` lines instead of a zone file",
    )
    parser.add_argument("--out", help="write here instead of stdout")
    args = parser.parse_args(argv)

    try:
        inventory = load(args.inventory)
        zones = inventory.get("zones")
        if not isinstance(zones, dict) or not zones:
            raise InventoryError("inventory has no `zones` object")
        if args.list:
            sys.stdout.write("".join(zone + "\n" for zone in sorted(zones)))
            return 0
        if not args.zone:
            raise InventoryError("--zone is required (or --list to see what the inventory holds)")
        if args.zone not in zones:
            raise InventoryError(
                f"zone {args.zone!r} is not in the inventory ({', '.join(sorted(zones))})"
            )
        if args.records:
            _soa, records = validate(args.zone, zones[args.zone])
            sys.stdout.write("".join(f"{owner}\t{rtype}\t{rdata}\n" for owner, _ttl, rtype, rdata in sorted(records, key=sort_key)))
            return 0
        text = render(args.zone, zones[args.zone])
    except InventoryError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if args.out:
        with open(args.out, "w", encoding="utf-8") as handle:
            handle.write(text)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
