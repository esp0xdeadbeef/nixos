#!/usr/bin/env bash
set -euo pipefail
# Every secret the s-nodus trial (cobalt-router-new) materializes must be
# decryptable by s-nodus itself, otherwise sops-install-secrets aborts the
# WHOLE manifest on the board and the trial loses internet, WiFi and the
# overlay at once (measured three times: 2026-11-09/10).
#
# The same boot-time sops manifest contract applies to s-router-neon-new:
# runtime.yaml supplies pppoe, delegated IPv6 and DNS secrets; if the current
# neon-new host age key is missing sops-install-secrets aborts setupSecrets in
# initrd and every container fails (measured 2026-12-25 on s-sigma).
#
# Hosts derive their age keys from /persist/root/.ssh/id_ed25519. The active
# key anchors live in .sops.yaml, and a rotation adds a new anchor while the
# old grace anchor remains; derive the required recipients from .sops.yaml so
# a rotation does not need a hardcoded key update in this script.
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

missing=0

check_family() {
  local label="$1" prefix="$2"
  shift 2
  local key f line
  local -a keys=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && keys+=("$line")
  done < <(
    grep -E "^[[:space:]]*-[[:space:]]+&${prefix}(-[0-9a-f]{8})?[[:space:]]+age1" .sops.yaml \
      | awk '{print $3}' | sort -u
  )
  if (( ${#keys[@]} == 0 )); then
    echo "[hook] sops: no .sops.yaml age anchor found for $label" >&2
    exit 1
  fi
  for f in "$@"; do
    [ -f "$f" ] || continue
    for key in "${keys[@]}"; do
      if ! grep -q "$key" "$f"; then
        echo "[hook] sops: $label key $key is not a recipient of $f" >&2
        echo "[hook] sops: run: sops updatekeys -y $f" >&2
        missing=1
      fi
    done
  done
}

# shellcheck disable=SC2046
check_family s-nodus s-nodus \
  prod-network/testing/secrets/devices/*.sops.yaml \
  secrets/s-router-cobalt*.yaml \
  secrets/s-router-cobalt*.yml

# shellcheck disable=SC2046
check_family s-router-neon-new s-router-neon \
  prod-network/testing/secrets/runtime.yaml \
  prod-network/testing/secrets/vlan2-reservations.json.age \
  prod-network/testing/secrets/vlan3-reservations.json.age \
  prod-network/testing/secrets/vlan2-reservation-names.json.age \
  secrets/s-router-neon-new*.yaml \
  secrets/s-router-neon-new*.yml \
  secrets/s-router-neon-nebula-garnet.yaml

if [ "$missing" -ne 0 ]; then
  echo "[hook] sops: fix the recipients above and re-stage the files" >&2
  exit 1
fi
exit 0
