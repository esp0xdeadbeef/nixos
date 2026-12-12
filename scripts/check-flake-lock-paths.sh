#!/usr/bin/env bash
# Refuse a flake.lock that pins an input to a local `path:` URL.
#
# flake.nix pins every layer input to a github ref. An evaluation that overrides
# an input with a local checkout (`--override-input <name> path:...`), or an
# impure re-lock of a dirty tree, rewrites the *lock* while leaving flake.nix
# untouched: the entries become `{"type": "path"}` pointing at a directory under
# someone's home. Committing that publishes a lock no other machine can
# evaluate, and it silently replaces the audited pins with whatever happens to
# be checked out locally.
#
# This is not hypothetical. Each network-* repository carries a
# "fix(flake): restore the github input pins a local path lock replaced"
# commit for exactly this reason, and this repository's own flake.lock was
# rewritten to path inputs during an ordinary `nix eval` of a dirty tree.
# check-prod-pins.sh cannot catch it: it compares the *prod* pins it knows
# about, and a path lock moves every input at once.
#
# The file is parsed as JSON rather than grepped, so a path input is found
# wherever it appears: a root input, a `follows` target, or a transitive node.
#
# Usage:
#   scripts/check-flake-lock-paths.sh                  # worktree flake.lock
#   scripts/check-flake-lock-paths.sh --staged         # index flake.lock
#   scripts/check-flake-lock-paths.sh --revs <sha>...  # flake.lock at each rev

set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)

read -r -d '' checker <<'PY' || true
import json
import re
import sys

label = sys.argv[1]
try:
    data = json.load(sys.stdin)
except json.JSONDecodeError as error:
    print(f"flake.lock is not valid JSON ({label}): {error}", file=sys.stderr)
    raise SystemExit(1)

# One lock carries many nodes per input (nix keeps the old ones as `_2`, `_3`,
# ...), so report each distinct local directory once, with the inputs it feeds.
by_path = {}
for node_id, node in sorted((data.get("nodes") or {}).items()):
    for field in ("locked", "original"):
        entry = node.get(field) or {}
        if entry.get("type") == "path":
            name = re.sub(r"_\d+$", "", node_id)
            by_path.setdefault(entry.get("path", ""), set()).add(name)

if by_path:
    print(
        f"flake.lock pins {len(by_path)} input path(s) to local directories ({label}):",
        file=sys.stderr,
    )
    for path, names in sorted(by_path.items()):
        print(f"  path:{path}  <- {', '.join(sorted(names))}", file=sys.stderr)
    print(
        "These pins only resolve on the machine that wrote them. Re-lock against "
        "the declared github inputs, e.g. `nix flake lock --refresh` from a clean "
        "tree, and review the diff before committing.",
        file=sys.stderr,
    )
    raise SystemExit(1)
PY

# The lock arrives on stdin; the label names where it came from so a --revs
# failure points at the commit.
check_lock() {
  python3 -c "$checker" "$1"
}

mode=${1:-worktree}

case "$mode" in
  worktree)
    lock="$repo_root/flake.lock"
    [ -f "$lock" ] || exit 0
    check_lock "$lock" <"$lock"
    ;;
  --staged)
    # Nothing to check when the lock is not part of the commit.
    if ! git -C "$repo_root" diff --cached --name-only -- flake.lock | grep -qx flake.lock; then
      exit 0
    fi
    git -C "$repo_root" show :flake.lock | check_lock "staged"
    ;;
  --revs)
    shift
    [ "$#" -gt 0 ] || exit 0
    for rev in "$@"; do
      # A revision without a lock (or an unknown one) is not this gate's
      # business: absence is not a path pin.
      if ! git -C "$repo_root" cat-file -e "${rev}:flake.lock" 2>/dev/null; then
        continue
      fi
      git -C "$repo_root" show "${rev}:flake.lock" | check_lock "${rev:0:12}:flake.lock"
    done
    ;;
  *)
    echo "usage: $0 [--staged | --revs <sha>...]" >&2
    exit 2
    ;;
esac

exit 0
