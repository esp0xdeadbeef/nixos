#!/usr/bin/env bash
# Check that the inventory we serve still matches what the delegated servers
# publish.
#
# R5 of docs/dns-requirements.md: while the delegation is not ours, the provider
# is authoritative and our zones must be a projection of the same data. The zone
# files are rendered from the inventory (`nixos/server/s-delta/render_zone.py`),
# so this compares *our intent* against the world instead of comparing one copy
# of the provider's answers with another -- a record that appears or disappears
# at the provider now shows up as a difference, in either direction.
#
# Read-only: decrypts the inventory, asks the delegated nameservers, prints what
# differs. Needs a SOPS identity that can read secrets/s-delta.yaml.
#
# Usage: scripts/check-dns-inventory-drift.sh [secrets-file]
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
secrets=${1:-$repo/secrets/s-delta.yaml}
renderer="$repo/nixos/server/s-delta/render_zone.py"

for tool in sops dig python3 awk; do
  command -v "$tool" >/dev/null || { echo "error: $tool is required" >&2; exit 2; }
done
[ -r "$secrets" ] || { echo "error: cannot read $secrets" >&2; exit 2; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0

sops -d --extract '["dns_inventory"]' "$secrets" > "$tmp/inventory.json" ||
  { echo "error: no dns_inventory in $secrets" >&2; exit 2; }

# Same rule the registry reads: NS lives in the AUTHORITY section of the
# referral, where +short never looks.
authority_of() {
  dig +norecurse +time=5 +tries=2 NS "$1" @ns1.dns.nl |
    awk '/AUTHORITY SECTION/{f=1;next} /^$/{f=0} f && $4=="NS"{print $5}' | sort
}

# rdata only: dig prints owner ttl class TYPE rdata, and only the last part is
# what a comparison can use.
served_rrset() {
  dig +noall +answer +time=3 +tries=1 "$2" "$1" @"$3" |
    awk -v t="$2" '$4 == t { $1=""; $2=""; $3=""; $4=""; sub(/^ +/, ""); print }' |
    sort | paste -sd'|' -
}

# `owner<TAB>TYPE<TAB>rdata-set` for one RRset, both sides in the same shape.
inventory_rrsets() {
  python3 "$renderer" --inventory "$tmp/inventory.json" --zone "$1" --records |
    awk -F'\t' '{ key = $1 "\t" $2; sets[key] = sets[key] (sets[key] == "" ? "" : "|") $3 }
                END { for (key in sets) print key "\t" sets[key] }' | sort
}

mapfile -t zones < <(python3 "$renderer" --inventory "$tmp/inventory.json" --list)
echo "checking ${#zones[@]} zone(s) in the inventory against the delegation"

for zone in "${zones[@]}"; do
  echo "== $zone"
  if ! python3 "$renderer" --inventory "$tmp/inventory.json" --zone "$zone" --out "$tmp/$zone.db"; then
    echo "  inventory render                        FAILED"
    fail=1
    continue
  fi

  mapfile -t auth < <(authority_of "$zone")
  if [ ${#auth[@]} -eq 0 ]; then
    echo "  registry delegation                     MISSING"
    fail=1
    continue
  fi
  server=${auth[0]}

  while IFS=$'\t' read -r owner rtype want; do
    [ -n "${rtype:-}" ] || continue
    got=$(served_rrset "$owner" "$rtype" "$server")
    if [ "$got" = "$want" ]; then
      continue
    fi
    printf '  DRIFT %-34s inventory[%s] authority[%s]\n' "$owner $rtype" "$want" "${got:-<none>}"
    fail=1
  done < <(inventory_rrsets "$zone")

  # Apex types the provider serves but the inventory does not declare: the
  # direction a copy can never notice. SOA is always ours to declare.
  declared=$( { echo SOA
    python3 "$renderer" --inventory "$tmp/inventory.json" --zone "$zone" --records |
      awk -F'\t' -v z="$zone." '$1 == z { print $2 }'
  } | sort -u)
  served=""
  for rtype in SOA NS A AAAA MX TXT CAA; do
    if [ -n "$(dig +short +time=3 +tries=1 "$rtype" "$zone" @"$server")" ]; then
      served="$served$rtype"$'\n'
    fi
  done
  extra=$(comm -13 <(printf '%s\n' "$declared") <(printf '%s\n' "$served" | grep -v '^$' | sort -u) | grep -v '^$' | paste -sd, -)
  if [ -n "$extra" ]; then
    printf '  APEX DRIFT                              served but not declared: %s\n' "$extra"
    fail=1
  fi
done

echo
if [ "$fail" -eq 0 ]; then
  echo "RESULT: OK — the inventory matches the delegated servers"
  exit 0
fi
echo "RESULT: FAIL — the inventory and the provider disagree; change the inventory or the provider, never the served copy"
exit 1
