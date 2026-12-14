#!/usr/bin/env bash
# Assert the zone shape that scores 100% on internet.nl.
#
# The registrar is the authoritative server *and* the DNSSEC signer for these
# domains, so the zone it serves is what the internet sees; this script is the
# check that it still holds the eleven rows the tests need, on every nameserver
# the delegation names (that provider updates its nodes minutes apart, so "one
# node shows it" is not convergence).
#
# It asserts *shape*, not addresses: this repository does not carry the edge's
# public addresses, and every row it does check (a TXT payload, a TLSA pin, an
# MX target having an address of its own) is what the tests actually fail on.
#
# The zone list is not hardcoded either -- the hosted names are identity values
# and stay out of this repository. They come from the arguments, from
# $INVENTORY (the pusher's inventory: its `zones =` line), or from any line of
# that file, so this script and the thing that pushes the records cannot drift.
#
#   scripts/check-dns-records.sh <zone> [zone …]
#   INVENTORY=~/github/www/config/dns-records.txt scripts/check-dns-records.sh
#
# Exit status is non-zero when any check fails.

set -euo pipefail

INVENTORY=${INVENTORY:-$HOME/github/www/config/dns-records.txt}
VALIDATOR=${VALIDATOR:-1.1.1.1}

DOMAINS=("$@")
if [[ ${#DOMAINS[@]} -eq 0 ]]; then
  if [[ -r $INVENTORY ]]; then
    # `zones = a b c` from the pusher's inventory.
    DOMAINS=($(sed -n 's/^[[:space:]]*zones[[:space:]]*=[[:space:]]*//p' "$INVENTORY"))
  fi
fi
if [[ ${#DOMAINS[@]} -eq 0 ]]; then
  echo "no zones: pass them as arguments or set INVENTORY" >&2
  exit 2
fi

fail=0
note() {
  printf '  %-11s %-15s %s\n' "$1" "$2" "$3"
  fail=1
}

# The answers for one owner/type, without quotes.
answers() {
  dig +short "$2" "$1" "@$3" 2>/dev/null | tr -d '"'
}

for domain in "${DOMAINS[@]}"; do
  printf '%s\n' "$domain"

  # The delegation's own servers are the ones that must agree.
  mapfile -t nameservers < <(
    dig +short NS "$domain" "@$VALIDATOR" 2>/dev/null | sed 's/\.$//'
  )
  if [[ ${#nameservers[@]} -eq 0 ]]; then
    note "-" NS "no delegation found"
    continue
  fi

  for ns in "${nameservers[@]}"; do
    # One SPF record, one DMARC record, one DKIM record. Two of any of them is a
    # permerror, which is exactly how two TXT rows at one name scored 54%.
    check_single() {
      local owner=$1 marker=$2 label=$3 count
      count=$(answers "$owner" TXT "$ns" | grep -c -- "$marker" || true)
      [[ $count -eq 1 ]] || note "$ns" "$label" "expected exactly 1, found $count"
    }
    check_single "$domain" 'v=spf1' SPF
    check_single "_dmarc.$domain" 'v=DMARC1' DMARC
    check_single "mail._domainkey.$domain" 'v=DKIM1' DKIM

    # The MX target must be a host with its own addresses. A wildcard CNAME
    # makes mail.<zone> resolve, but a resolver will not follow a CNAME for an
    # MX target, so internet.nl sees a mail server without an address and
    # reports the whole TLS section as not testable.
    mx_target=$(answers "$domain" MX "$ns" | awk '{print $2}' | sed 's/\.$//' | head -1)
    if [[ -z $mx_target ]]; then
      note "$ns" MX "no MX target"
    else
      [[ -z $(answers "$mx_target" CNAME "$ns") ]] ||
        note "$ns" MX "target $mx_target is a CNAME"
      [[ -n $(answers "$mx_target" A "$ns") ]] ||
        note "$ns" MX "target $mx_target has no A"
      [[ -n $(answers "$mx_target" AAAA "$ns") ]] ||
        note "$ns" MX "target $mx_target has no AAAA"

      # DANE pins the certificate the mail host presents on port 25, so the
      # record lives at the MX target's _25._tcp name and uses usage 3
      # (DANE-EE) with selector 1 and matching type 1 (SPKI, SHA-256).
      tlsa=$(answers "_25._tcp.$mx_target" TLSA "$ns")
      if [[ -z $tlsa ]]; then
        note "$ns" DANE "no TLSA at _25._tcp.$mx_target"
      else
        read -r usage selector matching _ <<<"$tlsa"
        [[ $usage == 3 && $selector == 1 && $matching == 1 ]] ||
          note "$ns" DANE "TLSA is $usage $selector $matching, want 3 1 1"
      fi
    fi
  done

  # DNSSEC has to validate end to end: the zone is signed by the registrar whose
  # DS the registry publishes, so a validating resolver must set AD.
  if dig +dnssec SOA "$domain" "@$VALIDATOR" | grep -q 'flags:.* ad;'; then
    printf '  %-11s %-15s %s\n' "-" DNSSEC "validated (AD)"
  else
    note "-" DNSSEC "not validated by $VALIDATOR (no AD)"
  fi
done

if ((fail)); then
  echo "FAIL: the zone shape does not match the 100% configuration" >&2
  exit 1
fi
echo "OK: every zone holds the eleven-row shape on every nameserver"
