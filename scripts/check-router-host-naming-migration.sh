#!/usr/bin/env bash
# Fail-closed guard for the router host naming migration plan.
#
# The migration plan (docs/router-host-naming-migration.md) is plan-only: it
# must never change a protected production surface. This guard reads a git
# range (default origin/testing..HEAD) and exits non-zero when any changed path
# is a protected production surface:
#
#   prod-network/prod/**            prod-network/current/**
#   prod-network/**                 (model/renderer output trees)
#   nixos/**/s-router-prod*         nixos/**/s-router-legacy-prod*
#   nixos/**/s-router-neon-prod*
#   secrets/s-router-prod*          secrets/s-router-legacy-prod*
#   secrets/s-router-neon-prod*
#   ssh-keys/deadbeef/*prod*        ssh-keys/deadbeef/s-router-*
#   flake.nix / flake.lock          only when *prod* input pins changed
#
# It is intentionally independent of scripts/check-prod-paths.sh (the commit
# and push gate); this one is the checklist's own proof that the plan change
# stayed out of protected surfaces.
#
# Usage:
#   scripts/check-router-host-naming-migration.sh [<base>..<tip>]  # default origin/testing..HEAD
#   scripts/check-router-host-naming-migration.sh --selftest
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DEFAULT_RANGE="origin/testing..HEAD"

# --------------------------------------------------------------- matcher ---
# Explicit bash pattern matching, never one fragile awk/grep expression.
is_protected() {
  local path=$1
  case "$path" in
    # Whole-directory production model surfaces and other prod-network trees
    # (docs/README stay readable for the checklist).
    prod-network/prod | prod-network/prod/*) return 0 ;;
    prod-network/current | prod-network/current/*) return 0 ;;
    prod-network/*)
      case "$path" in
        prod-network/README.md | prod-network/*.md) return 1 ;;
        *) return 0 ;;
      esac
      ;;

    # Prod router host config trees at any depth: server, nixos-shell-vm,
    # dedicated-vm, old, ... .
    nixos/*/s-router-prod* | nixos/*/*/s-router-prod* | nixos/*/*/*/s-router-prod*) return 0 ;;
    nixos/*/s-router-legacy-prod* | nixos/*/*/s-router-legacy-prod* | nixos/*/*/*/s-router-legacy-prod*) return 0 ;;
    nixos/*/s-router-neon-prod* | nixos/*/*/s-router-neon-prod* | nixos/*/*/*/s-router-neon-prod*) return 0 ;;

    # Prod router secrets (flat secrets/ contract).
    secrets/s-router-prod* | secrets/s-router-legacy-prod* | secrets/s-router-neon-prod*) return 0 ;;

    # Prod router SSH material.
    ssh-keys/deadbeef/*prod*) return 0 ;;
    ssh-keys/deadbeef/s-router-*) return 0 ;;
  esac
  return 1
}

# --------------------------------------------------------------- helpers ---
# Canonical JSON of a lock tree-ish's *prod* closure: every root input whose
# name contains "prod" plus every node reachable from it.
lock_prod_closure() {
  local rev=$1 content
  content=$(git -C "$repo_root" show "$rev:flake.lock" 2>/dev/null || true)
  [ -n "$content" ] || content='{}'
  printf '%s' "$content" | python3 -c '
import json, sys

try:
    data = json.load(sys.stdin)
except Exception:
    print("{}")
    raise SystemExit(0)
nodes = data.get("nodes") or {}
root_inputs = (nodes.get(data.get("root")) or {}).get("inputs") or {}
protected_roots = {name: ref for name, ref in root_inputs.items() if "prod" in name}


def resolve(ref):
    if isinstance(ref, str):
        return ref
    if not isinstance(ref, list) or not ref:
        return None
    head = root_inputs.get(ref[0])
    if isinstance(head, list):
        head = head[0] if head else None
    node = head if isinstance(head, str) else None
    for part in ref[1:]:
        if not isinstance(node, str):
            return None
        inputs = (nodes.get(node) or {}).get("inputs") or {}
        nxt = inputs.get(part)
        if nxt is None:
            return None
        node = nxt if isinstance(nxt, str) else (nxt[0] if isinstance(nxt, list) and nxt else None)
    return node


closure = set()
stack = [resolve(ref) for ref in protected_roots.values()]
while stack:
    name = stack.pop()
    if not isinstance(name, str) or name in closure or name not in nodes:
        continue
    closure.add(name)
    for value in (nodes[name].get("inputs") or {}).values():
        target = resolve(value)
        if target:
            stack.append(target)
print(json.dumps(
    {"roots": protected_roots, "closure": {name: nodes[name] for name in sorted(closure)}},
    sort_keys=True,
))
'
}

# flake.nix/flake.lock are protected only for prod input pin changes.
flake_diff_touches_prod() {
  local base=$1 tip=$2 diff
  diff=$(git -C "$repo_root" diff --unified=0 "$base" "$tip" -- flake.nix 2>/dev/null || true)
  if [ -n "$diff" ] && printf '%s\n' "$diff" | grep -qE '^[+-].*prod'; then
    return 0
  fi
  [ "$(lock_prod_closure "$base")" != "$(lock_prod_closure "$tip")" ] && return 0
  return 1
}

# -------------------------------------------------------------- selftest ---
selftest() {
  local failed=0 path good bad
  local -a bad_shapes=(
    "prod-network/prod/intent-neon.nix"
    "prod-network/prod/inventory-neon.nix"
    "prod-network/current/inventory-neon.nix"
    "prod-network/prod/sub/deep/file.nix"
    "prod-network/testing/intent-neon.nix"
    "nixos/server/s-router-prod/default.nix"
    "nixos/server/s-router-prod-extra/default.nix"
    "nixos/virtual-machine/nixos-shell-vm/s-router-prod/default.nix"
    "nixos/virtual-machine/nixos-shell-vm/s-router-legacy-prod/default.nix"
    "nixos/virtual-machine/nixos-shell-vm/s-router-neon-prod/default.nix"
    "nixos/virtual-machine/nixos-shell-vm/s-router-neon-prod/renderers.nix"
    "secrets/s-router-prod.yaml"
    "secrets/s-router-legacy-prod.yaml"
    "secrets/s-router-neon-prod-vm-macs.yaml"
    "ssh-keys/deadbeef/s-router-prod/authorized_keys"
    "ssh-keys/deadbeef/s-router-neon-prod/authorized_keys"
  )
  local -a good_shapes=(
    "docs/router-host-naming-migration.md"
    "scripts/check-router-host-naming-migration.sh"
    "README.md"
    "nixos/server/nixos-shell-vm-inventory.nix"
    "prod-network/README.md"
  )
  for path in "${bad_shapes[@]}"; do
    if ! is_protected "$path"; then
      echo "selftest FAIL: protected shape not flagged: $path" >&2
      failed=1
    fi
  done
  for path in "${good_shapes[@]}"; do
    if is_protected "$path"; then
      echo "selftest FAIL: allowed shape flagged: $path" >&2
      failed=1
    fi
  done
  # Optional pipe mode: stdin carries one path per line; each must classify
  # identically to the built-in expectation (bad shapes flagged, others not).
  if [ ! -t 0 ]; then
    local stdin_count=0
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      stdin_count=$((stdin_count + 1))
      if is_protected "$path"; then
        local known_bad=0
        for bad in "${bad_shapes[@]}"; do
          [ "$path" = "$bad" ] && known_bad=1
        done
        if [ "$known_bad" -eq 0 ]; then
          echo "selftest FAIL: stdin path flagged but not a known-bad shape: $path" >&2
          failed=1
        fi
      else
        local known_good=0
        for good in "${good_shapes[@]}"; do
          [ "$path" = "$good" ] && known_good=1
        done
        if [ "$known_good" -eq 0 ]; then
          echo "selftest FAIL: stdin path not flagged but expected protected: $path" >&2
          failed=1
        fi
      fi
    done
    echo "selftest stdin: checked $stdin_count path(s)" >&2
  fi
  if [ "$failed" -ne 0 ]; then
    echo "router-host-naming-migration guard selftest: FAIL" >&2
    exit 1
  fi
  echo "router-host-naming-migration guard selftest: PASS (${#bad_shapes[@]} protected shapes flagged, ${#good_shapes[@]} allowed shapes accepted)"
}

# ------------------------------------------------------------------ main ---
case "${1:-}" in
  --selftest)
    selftest
    exit 0
    ;;
esac

range=${1:-$DEFAULT_RANGE}
case "$range" in
  *..*) ;;
  *)
    echo "usage: $0 [<base>..<tip>] | --selftest" >&2
    exit 2
    ;;
esac
base=${range%%..*}
tip=${range##*..}
[ -n "$base" ] && [ -n "$tip" ] || {
  echo "usage: $0 [<base>..<tip>] | --selftest" >&2
  exit 2
}

mapfile -t changed < <(git -C "$repo_root" diff --name-only "$base" "$tip")
protected=()
for path in "${changed[@]}"; do
  [ -n "$path" ] || continue
  if is_protected "$path"; then
    protected+=("$path")
  fi
done
for path in "${changed[@]}"; do
  case "$path" in
    flake.nix | flake.lock)
      if flake_diff_touches_prod "$base" "$tip"; then
        protected+=("$path")
      fi
      ;;
  esac
done

if [ "${#protected[@]}" -gt 0 ]; then
  echo "router-host-naming-migration guard: FAIL (range $range)" >&2
  printf '  protected path changed: %s\n' "${protected[@]}" >&2
  echo >&2
  echo "The migration plan is plan-only. Editing these paths requires explicit," >&2
  echo "current, per-session operator permission naming the exact files plus a" >&2
  echo "rebuild window (AGENTS.md). The migration is not executed here." >&2
  exit 1
fi

echo "router-host-naming-migration guard: PASS (range $range, ${#changed[@]} changed path(s), 0 protected)"
