#!/usr/bin/env bash
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

update_yaml_secrets() {
  local file

  # Keep the testing model's boot-time secret files in the rotation alongside
  # secrets/: runtime.yaml supplies s-router-neon-new pppoe/subnet secrets and
  # the devices are the per-host DHCP identities. Protected prod/current trees
  # stay operator-owned and are deliberately not touched here.
  for file in \
    secrets/*.yaml \
    prod-network/testing/secrets/runtime.yaml \
    prod-network/testing/secrets/devices/*.sops.yaml; do
    [[ -f "$file" ]] || continue
    grep -q 'sops:' "$file" || continue

    printf 'updatekeys %s\n' "$file"
    sops updatekeys -y "$file"
  done
}

update_json_age_secrets() {
  local file

  for file in \
    secrets/*.json.age \
    prod-network/testing/secrets/vlan2-reservations.json.age \
    prod-network/testing/secrets/vlan3-reservations.json.age \
    prod-network/testing/secrets/vlan2-reservation-names.json.age; do
    [[ -f "$file" ]] || continue
    grep -q '"sops"' "$file" || continue

    printf 'updatekeys %s\n' "$file"
    sops updatekeys -y --input-type json "$file"
  done
}

update_yaml_secrets
update_json_age_secrets
