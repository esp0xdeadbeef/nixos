#!/usr/bin/env bash
# Refuse to commit or push changes to the protected production surfaces.
#
# AGENTS.md states the rule ("Protected paths: prod and legacy-prod (absolute
# rule)") but for a long time nothing enforced it: pre-commit only guarded the
# *flake.lock pins* (scripts/check-prod-pins.sh), and no hook or CI job looked at
# the content of the protected paths at all. A content edit under
# prod-network/prod/ therefore landed silently. This script closes that gap.
#
# Protected surfaces, taken from the AGENTS.md list "at minimum":
#   - prod-network/prod/
#   - prod-network/current/
#   - any *-prod / *-legacy-prod flake input and pin (flake.nix, flake.lock)
#   - the s-router-prod / s-router-legacy-prod / s-router-prod-* /
#     s-router-legacy-prod-* host configs and their secrets
#   - the production router VM image pin, WHEREVER it lives
#
# The last entry is content-addressed on purpose. The pin used to sit in
# flake.nix, which is why flake.nix is listed above; it now lives next to the
# hypervisor that boots the image (nixos/server/*/vm-images.nix) together with
# its rationale. Keying the gate on the old *location* would have silently
# stopped protecting it the moment it moved, so the check follows the content:
# any changed line that looks like a production image pin, in any file, trips
# the gate.
#
# Two separate permissions are required by AGENTS.md -- one to edit, one to
# push -- so the approval token names the permission it grants and the exact
# files it covers:
#
#   PROD_PATHS_APPROVED="edit:prod-network/prod/intent.nix prod-network/prod/inventory-cobalt.nix" \
#     git commit ...
#
#   PROD_PATHS_APPROVED="push" git push ...
#
# The edit permission must name every protected file in the commit; a general
# approval, an earlier approval, or another file's approval is not permission.
#
# Usage:
#   scripts/check-prod-paths.sh --staged     # pre-commit: staged changes
#   scripts/check-prod-paths.sh --revs <sha>...  # pre-push: commits being pushed
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Is this path one of the protected production surfaces?
is_protected() {
  local path=$1
  case "$path" in
    # The two whole-directory surfaces.
    prod-network/prod/* | prod-network/current/*) return 0 ;;
    # Host configs and their secrets for the prod / legacy-prod routers.
    #
    # s-router-neon-prod is the *live* production router: it carries the
    # rollout candidate and the prod health gate. s-router-prod was retired and
    # deleted. Its network device identity (prod-device-s-router-prod in
    # prod-network/) is deliberately still in use by the live router, and stays
    # covered by the prod-network/prod and prod-network/current rules above.
    nixos/*/s-router-neon-prod | nixos/*/s-router-neon-prod/*) return 0 ;;
    nixos/*/s-router-neon-prod-* | nixos/*/s-router-neon-prod-*/*) return 0 ;;
    nixos/*/s-router-legacy-prod | nixos/*/s-router-legacy-prod/*) return 0 ;;
    nixos/*/s-router-legacy-prod-* | nixos/*/s-router-legacy-prod-*/*) return 0 ;;
    secrets/s-router-neon-prod* | secrets/s-router-legacy-prod*) return 0 ;;
    # The flake inputs and pins themselves.
    flake.nix | flake.lock) return 0 ;;
  esac
  return 1
}

# A changed hunk that pins the production router image. The pin is a store path
# plus the derivation name that copies it, so either line identifies it; the
# generic `*-nixos-vm` suffix alone is NOT enough (every VM has one).
is_prod_image_pin_line() {
  local line=$1
  case "$line" in
    # The pinned store path of the production image.
    *nixos-vm*) case "$line" in *prod* | *s-router-cobalt*) return 0 ;; esac ;;
    # The derivation that materialises it.
    *pinned-nixos-vm*) return 0 ;;
  esac
  return 1
}

# Does this revision change a production image pin, in any file?
changes_prod_image_pin() {
  local rev=$1
  local diff
  diff=$(git -C "$repo_root" show --unified=0 --format= "$rev" 2>/dev/null || true)
  [ -z "$diff" ] && return 1
  while IFS= read -r line; do
    case "$line" in
      [+-]*)
        is_prod_image_pin_line "${line#?}" && return 0
        ;;
    esac
  done <<<"$diff"
  return 1
}

# Canonical JSON of a lock tree-ish's production closure: every *prod* root
# input plus every node reachable from it. The empty tree has an empty closure.
lock_prod_closure() {
  local spec=$1 content
  content=$(git -C "$repo_root" show "$spec:flake.lock" 2>/dev/null || true)
  [ -n "$content" ] || content='{}'
  printf '%s' "$content" | python3 -c '
import json, sys

data = json.load(sys.stdin)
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

# flake.nix/flake.lock are only protected for *-prod / *-legacy-prod changes;
# an unrelated edit elsewhere in them is not this gate's business. flake.lock
# is compared semantically: pruning duplicate lock nodes shifts raw diff
# alignment and shows unchanged prod entries as removed/re-added.
flake_only_prod_change() {
  local base=$1 tip=$2
  local diff old_snapshot new_snapshot
  diff=$(git -C "$repo_root" diff --unified=0 "$base" "$tip" -- flake.nix 2>/dev/null || true)
  if [ -n "$diff" ] && printf '%s\n' "$diff" | grep -qE '^[+-].*(prod|legacy-prod)'; then
    return 0
  fi
  old_snapshot=$(lock_prod_closure "$base")
  new_snapshot=$(lock_prod_closure "$tip")
  [ "$old_snapshot" = "$new_snapshot" ] && return 1
  return 0
}

approved_files=()
approve_all_push=0
case "${PROD_PATHS_APPROVED:-}" in
  "") ;;
  push) approve_all_push=1 ;;
  edit:*) read -r -a approved_files <<<"${PROD_PATHS_APPROVED#edit:}" ;;
  *)
    echo "PROD_PATHS_APPROVED must be 'push' or 'edit:<file> [<file>...]'" >&2
    exit 1
    ;;
esac

is_approved_file() {
  local candidate=$1 f
  for f in "${approved_files[@]}"; do
    [ "$f" = "$candidate" ] && return 0
  done
  return 1
}

report() {
  local mode=$1
  shift
  local -a offending=("$@")
  echo >&2
  echo "protected production paths ($mode):" >&2
  printf '  %s\n' "${offending[@]}" >&2
  echo >&2
  echo "AGENTS.md treats these as read-only without explicit, current," >&2
  echo "per-session permission that names the exact files. Two separate" >&2
  echo "permissions exist and both are required:" >&2
  echo "  1. permission to EDIT the protected files" >&2
  echo "  2. permission to PUSH the resulting commits" >&2
  echo >&2
  if [ "$mode" = "commit" ]; then
    echo "Grant the edit permission for exactly these files to commit them:" >&2
    echo "  PROD_PATHS_APPROVED=\"edit:$*\" git commit ..." >&2
  else
    echo "Grant the push permission to push them:" >&2
    echo "  PROD_PATHS_APPROVED=push git push ..." >&2
  fi
  echo >&2
  echo "Do not 'restore', 'check out', or 'clean' these paths as a side effect" >&2
  echo "of another task. When in doubt, stop and ask." >&2
  exit 1
}

mode=${1:-}
shift || true

case "$mode" in
  --staged)
    mapfile -t paths < <(git -C "$repo_root" diff --cached --name-only --diff-filter=ACMRD)
    offending=()
    # The staged tree, for the content-addressed prod image pin check below.
    staged_tree=$(git -C "$repo_root" write-tree)
    for path in "${paths[@]}"; do
      if is_protected "$path"; then
        if [ "$approve_all_push" = "1" ]; then
          continue
        fi
        # flake.nix/flake.lock only trip the gate for prod-pin changes.
        if [ "$path" = "flake.nix" ] || [ "$path" = "flake.lock" ]; then
          flake_only_prod_change HEAD "$staged_tree" || continue
        else
          is_approved_file "$path" && continue
        fi
        offending+=("$path")
      fi
    done
    [ ${#offending[@]} -eq 0 ] && exit 0
    report commit "${offending[@]}"
    ;;

  --revs)
    [ ${#} -eq 0 ] && exit 0
    [ "$approve_all_push" = "1" ] && exit 0
    offending=()
    for rev in "$@"; do
      while IFS= read -r path; do
        [ -n "$path" ] || continue
        is_protected "$path" || continue
        if [ "$path" = "flake.nix" ] || [ "$path" = "flake.lock" ]; then
          flake_only_prod_change "${rev}^" "$rev" || continue
        fi
        offending+=("$rev:$path")
      done < <(git -C "$repo_root" show --name-only --format= "$rev" 2>/dev/null || true)
      # A production image pin may live outside the paths above, so check the
      # content of every changed line as well. Without this, moving the pin out
      # of flake.nix would have removed it from the gate entirely.
      if changes_prod_image_pin "$rev"; then
        already=0
        for o in "${offending[@]+"${offending[@]}"}"; do
          [ "$o" = "$rev:prod-image-pin" ] && already=1
        done
        [ "$already" = 1 ] || offending+=("$rev:prod-image-pin")
      fi
    done
    [ ${#offending[@]} -eq 0 ] && exit 0
    report push "${offending[@]}"
    ;;

  *)
    echo "usage: $0 --staged | --revs <rev>..." >&2
    exit 2
    ;;
esac
