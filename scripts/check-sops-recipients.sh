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
# Hosts derive their age keys from /persist/root/.ssh/id_ed25519.
S_NODUS_KEY="age15m0funarzswmyw98ut3yt49pd885rzdkswu6ael08506y3eladjqvj92q6"
S_ROUTER_NEON_NEW_KEY="age1wdlf7w9hfjwjt9xggf7pd9vd24rj50m6yq8wayfkdqflkgscuuxq8rsrds"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

check_recipient() {
  local key="$1" label="$2"
  shift 2
  local f
  for f in "$@"; do
    [ -f "$f" ] || continue
    if ! grep -q "$key" "$f"; then
      echo "[hook] sops: $label is not a recipient of $f" >&2
      echo "[hook] sops: run: sops updatekeys -y $f" >&2
      missing=1
    fi
  done
}

missing=0
# shellcheck disable=SC2046
check_recipient "$S_NODUS_KEY" s-nodus \
  prod-network/testing/secrets/devices/*.sops.yaml \
  secrets/s-router-cobalt*.yaml \
  secrets/s-router-cobalt*.yml
# shellcheck disable=SC2046
check_recipient "$S_ROUTER_NEON_NEW_KEY" s-router-neon-new \
  prod-network/testing/secrets/runtime.yaml \
  prod-network/testing/secrets/vlan2-reservations.json.age \
  prod-network/testing/secrets/vlan3-reservations.json.age \
  prod-network/testing/secrets/vlan2-reservation-names.json.age \
  secrets/s-router-neon-new*.yaml \
  secrets/s-router-neon-new*.yml

if [ "$missing" -ne 0 ]; then
  echo "[hook] sops: fix the recipients above and re-stage the files" >&2
  exit 1
fi
exit 0
