#!/usr/bin/env bash
# Structural code-reuse guard for the network-* workspace.
#
# Provenance: FS-981 (no dead source files/modules/scripts or dual legacy
# mechanisms), FS-984 (legacy feature removal/current-spec authority), FS-985
# (canonical branch-based flake inputs) and FS-166 (layer-entry scenarios use
# real canonical inputs).  It encodes the refactor invariants so a later commit
# cannot silently re-copy a shared helper or re-lock a flake input to a local
# path.  Run from the workspace root (`../network-codex-agent/scripts`).
set -euo pipefail

root="${1:-$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../.." && pwd)}"
cd "$root"
rc=0
fail() { echo "FAIL: $*" >&2; rc=1; }

# 1. Exactly one canonical run-all-tests.sh and pre-commit hook live in the shared
#    home; per-repo copies are defects.
shopt -s nullglob
# Per-repo run-all-tests.sh files must be thin delegation shims, never a second
# copy of the runner: reject any shim that does not exec the shared runner.
for f in network-*/run-all-tests.sh; do
  [ -e "$f" ] || continue
  grep -q 'nixos/library/network/run-all-tests.sh' "$f" || fail "per-repo duplicate runner: $f"
done
[ -x nixos/library/network/run-all-tests.sh ] || fail "missing shared runner"
[ -x nixos/library/network/pre-commit-nix-parse.sh ] || fail "missing shared hook"

# 2. controlled-skip.nix has one owner (network-compiler); no duplicate copies.
skip_copies=$(ls network-*/lib/controlled-skip.nix 2>/dev/null || true)
for f in $skip_copies; do
  [ "$f" = "network-compiler/lib/controlled-skip.nix" ] || fail "duplicate controlled-skip: $f"
done
[ -f network-compiler/lib/controlled-skip.nix ] || fail "missing canonical controlled-skip"

# 3. No flake.lock pins a network-* input to a local path (FS-985).
for lock in network-*/flake.lock nixos/flake.lock; do
  [ -f "$lock" ] || continue
  if python3 - "$lock" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
bad = []
for name, node in d.get("nodes", {}).items():
    if not isinstance(node, dict): continue
    locked = node.get("locked", {})
    if locked.get("type") == "path" and (name.startswith("network-") or str(locked.get("path","")).find("network-") >= 0):
        bad.append(name)
raise SystemExit(1 if bad else 0)
PY
  then :; else fail "path-locked network input in $lock"; fi
done

# 4. Shared model fixture helper stays in the owning repo.
[ -f network-labs/tests/lib/model-fixture.sh ] || fail "missing model-fixture helper"

if [ $rc -eq 0 ]; then echo "PASS network code reuse (shared runner/hook, one controlled-skip, pinned inputs)"; fi
exit $rc
