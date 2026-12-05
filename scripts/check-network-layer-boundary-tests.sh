#!/usr/bin/env bash
# GAMP-ID: FS-173-HDS-010-SDS-010
# GAMP-ID: FS-465-HDS-010-SDS-010
# GAMP-SCOPE: cross-repository presence gate; not validation evidence
#
# FS-173 Layer Boundary Contract: every layer in the network-* chain states one
# boundary (allowed input, output, upstream reference, minimal valid input,
# rejected foreign input) and one focused case proves it in both directions.
#
# The specification lives in the controlled tree
# (network-codex-agent/GAMP/HDS/FS-173-HDS-010.md, its SDS, and one SMS per
# layer). The proof lives in the owning repository. This gate fails when either
# side is missing, so "every layer has its boundary test" is a check rather
# than a claim, and a dropped case cannot be mistaken for a passing one.
#
# Usage:
#   NETWORK_WORKSPACE_ROOT=~/github bash scripts/check-network-layer-boundary-tests.sh
#
# The workspace root defaults to the parent of this repository, which is the
# layout every network-* checkout uses.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
workspace="${NETWORK_WORKSPACE_ROOT:-$(cd "${repo_root}/.." && pwd)}"
controlled="${workspace}/network-codex-agent"

failures=0
fail() {
  printf 'FAIL %s\n' "$*" >&2
  failures=$((failures + 1))
}

# --- the controlled specification side --------------------------------------
for document in \
  GAMP/HDS/FS-173-HDS-010.md \
  GAMP/SDS/FS-173-HDS-010-SDS-010.md \
  GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-010.md \
  GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-020.md \
  GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-030.md \
  GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-040.md \
  GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-050.md \
  GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-060.md \
  GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-070.md \
  GAMP/HDS/FS-465-HDS-010.md \
  GAMP/SDS/FS-465-HDS-010-SDS-010.md \
  GAMP/SMS/FS-465-HDS-010-SDS-010-SMS-010.md \
  GAMP/SMS/FS-465-HDS-010-SDS-010-SMS-020.md
do
  [[ -f "${controlled}/${document}" ]] || fail "${controlled}/${document} is missing; the boundary has no specification"
done

# --- the per-layer focused cases -------------------------------------------
check_case() {
  local repository="$1"
  local trace="$2"
  local entrypoint="${workspace}/${repository}/tests/${trace}.sh"
  local case_root="${workspace}/${repository}/tests/lib/${trace}"
  if [[ ! -e "${entrypoint}" ]]; then
    fail "${entrypoint} is missing; ${repository} has no focused case for ${trace}"
    return
  fi

  # The trace header may live on the entrypoint (standalone case) or on the
  # case files under tests/lib/<trace>/ (a dispatcher shared by many cases).
  local header_found=0
  if grep -Fq "# GAMP-ID: ${trace}" "${entrypoint}"; then
    header_found=1
  fi
  if [[ -d "${case_root}" ]] && grep -RFq "# GAMP-ID: ${trace}" "${case_root}"; then
    header_found=1
  fi
  if ((header_found == 0)); then
    fail "${repository}: neither ${entrypoint} nor ${case_root}/ carries '# GAMP-ID: ${trace}'"
  fi

  if [[ -L "${entrypoint}" ]]; then
    # A dispatcher forwards to cases; it is not a case itself.
    if [[ ! -d "${case_root}" ]] || ! find "${case_root}" -maxdepth 1 -name '*.sh' -type f | grep -q .; then
      fail "${repository}: ${entrypoint} dispatches to ${case_root}/, which holds no case"
    fi
  elif [[ "$(wc -l <"${entrypoint}")" -lt 5 ]]; then
    fail "${entrypoint} is a stub, not a case"
  fi
}

check_case network-compiler FS-173-HDS-010-SDS-010-SMS-010
check_case network-forwarding-model FS-173-HDS-010-SDS-010-SMS-020
check_case network-control-plane-model FS-173-HDS-010-SDS-010-SMS-030
check_case network-realization-model FS-173-HDS-010-SDS-010-SMS-040
check_case network-realization-schema FS-173-HDS-010-SDS-010-SMS-050
for renderer in \
  network-renderer-access-endpoint-nixos \
  network-renderer-containerlab-linux-backend \
  network-renderer-nebula \
  network-renderer-nixos \
  network-renderer-openconfig \
  network-renderer-wireguard
do
  check_case "${renderer}" FS-173-HDS-010-SDS-010-SMS-060
done
check_case network-labs FS-173-HDS-010-SDS-010-SMS-070

# FS-465: the overlay transport contract applies to every selected technology.
check_case network-control-plane-model FS-465-HDS-010-SDS-010-SMS-010
check_case network-renderer-nixos FS-465-HDS-010-SDS-010-SMS-020

if ((failures > 0)); then
  printf 'FAIL FS-173-HDS-010-SDS-010: %s missing or incomplete boundary case(s) under %s\n' \
    "${failures}" "${workspace}" >&2
  exit 1
fi

printf 'PASS FS-173-HDS-010-SDS-010: every layer declares its boundary and carries one focused case under %s\n' \
  "${workspace}"
printf 'PASS FS-465-HDS-010-SDS-010: the overlay transport contract carries its focused cases under %s\n' \
  "${workspace}"
