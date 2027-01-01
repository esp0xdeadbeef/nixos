#!/usr/bin/env bash
# Refuse to move a protected production pin without an explicit approval.
#
# The protected pins are the `*-prod` / `*-legacy-prod` flake inputs AND every
# node reachable from them in flake.lock.  They are ordinary entries in
# flake.lock, so a plain `nix flake update` -- including the nightly workflow in
# .github/workflows/flake-lock-update-main.yml -- can move both the root inputs
# and any unpinned transitive input they resolve to.  That is unacceptable: the
# production and legacy production network shapes are the surfaces a live site
# runs on.
#
# Mechanism: ci/prod-pins.lock is a committed snapshot of the full production
# closure.  It records:
#
#   * flake.nix by content hash (it is what wires the production inputs into
#     the outputs, so a pin can move with flake.lock untouched simply by
#     editing which input a prod host resolves);
#   * the root input entries for every *prod* input;
#   * every lock node reachable from those inputs through literal node refs or
#     follows paths, including its locked revision, hash and input/follows
#     edges.  A follows rewrite that changes the resolved pin without changing
#     a rev line is therefore caught too.
#
# Any change is a diff in this repo, and this check fails until the snapshot is
# regenerated in the same commit -- which makes the bump visible in review
# instead of arriving through an unattended job.
#
# Approve a real bump with:
#   PROD_PINS_APPROVED=1 scripts/check-prod-pins.sh --write   # then commit both
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
lock="$repo_root/flake.lock"
snapshot="$repo_root/ci/prod-pins.lock"

current=$(mktemp)
trap 'rm -f "$current"' EXIT

python3 - "$lock" "$repo_root/flake.nix" > "$current" <<'PY'
import hashlib
import json
import sys

lock_path, flake_path = sys.argv[1], sys.argv[2]
data = json.load(open(lock_path, encoding="utf-8"))
nodes = data.get("nodes") or {}
root = data.get("root")
if root not in nodes:
    raise SystemExit(f"{lock_path}: missing root node {root!r}")
root_inputs = nodes[root].get("inputs") or {}

protected_roots = {
    name: ref for name, ref in root_inputs.items() if "prod" in name
}


def resolve(ref):
    """Resolve a lock input reference to a node name.

    A string is a direct node reference.  A list is a follows path rooted at
    the lock's root input namespace: ["input", "subinput", ...].
    """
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
leaks = set()
stack = []
for ref in protected_roots.values():
    target = resolve(ref)
    if target:
        stack.append(target)

while stack:
    name = stack.pop()
    if not isinstance(name, str) or name in closure or name not in nodes:
        continue
    closure.add(name)
    for value in (nodes[name].get("inputs") or {}).values():
        if isinstance(value, list) and value:
            if value[0] not in protected_roots:
                leaks.add(json.dumps(value, separators=(",", ":")))
        target = resolve(value)
        if target:
            stack.append(target)

flake_data = open(flake_path, "rb").read()
snapshot = {
    "__flake.nix__": {
        "sha256": hashlib.sha256(flake_data).hexdigest(),
        "bytes": len(flake_data),
    },
    "__root_inputs__": protected_roots,
    "__closure__": {name: nodes[name] for name in sorted(closure)},
    "__leaks__": sorted(leaks),
}
print(json.dumps(snapshot, indent=2, sort_keys=True))
PY

# Shared `*-prod` inputs are forbidden: neon and cobalt production pins must be
# per-site (`*-neon-prod` / `*-cobalt-prod`; legacy keeps `*-legacy-prod`) so a
# bump for one router cannot move the other site (2026-12-29 incident).
unscoped=$(python3 - "$lock" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
root_inputs = (d.get("nodes", {}).get(d.get("root"), {}) or {}).get("inputs", {})
bad = [
    name for name in sorted(root_inputs)
    if "prod" in name and not re.search(r"-(neon|cobalt|legacy)-prod(?:$|-)", name)
]
for name in bad:
    print(name)
PY
)
if [ -n "$unscoped" ]; then
  echo "shared (non-site-scoped) production inputs are not allowed:" >&2
  printf '%s\n' "$unscoped" >&2
  echo >&2
  echo "Use *-neon-prod and *-cobalt-prod (and *-legacy-prod) pins instead of a" >&2
  echo "shared *-prod input, so one site's bump cannot move another site." >&2
  exit 1
fi

# Mutable input sources defeat pinning entirely: a `path:` (or file/git+file)
# input follows the working tree, so a rebuild silently produces different
# artifacts with flake.lock unchanged -- the same failure mode as a derived
# image, and the reason the protected pins are rev-pinned in flake.nix URLs.
# Refuse to let one into the tree at all.
mutable=$(grep -nE 'url[[:space:]]*=[[:space:]]*"(path|file|git\+file):' "$repo_root/flake.nix" || true)
pathnodes=$(python3 - "$lock" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for name, node in d["nodes"].items():
    if name == "root":
        continue
    locked = node.get("locked") or {}
    if locked.get("type") == "path":
        print(f"{name}: path:{locked.get('path')}")
PY
)
if [ -n "$mutable" ] || [ -n "$pathnodes" ]; then
  echo "mutable (unpinnable) flake inputs are not allowed:" >&2
  [ -n "$mutable" ] && printf '%s\n' "$mutable" >&2
  [ -n "$pathnodes" ] && printf '%s\n' "$pathnodes" >&2
  echo >&2
  echo "A path:/file:/git+file: input follows the working tree, so builds change" >&2
  echo "with flake.lock untouched. Pin an exact commit or a rev-pinned URL instead." >&2
  exit 1
fi

if [ "${1:-}" = "--write" ]; then
  [ "${PROD_PINS_APPROVED:-0}" = "1" ] || {
    echo "refusing to rewrite ci/prod-pins.lock: set PROD_PINS_APPROVED=1 to approve the bump" >&2
    exit 1
  }
  cp "$current" "$snapshot"
  echo "ci/prod-pins.lock updated; commit it together with flake.lock"
  exit 0
fi

if ! python3 - "$snapshot" "$current" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    expected = json.load(fh)
with open(sys.argv[2], encoding="utf-8") as fh:
    actual = json.load(fh)

if expected == actual:
    raise SystemExit(0)

def short(value):
    return json.dumps(value, sort_keys=True)

print("--- ci/prod-pins.lock")
print("+++ flake.lock (current)")
for key in sorted(set(expected) | set(actual)):
    if expected.get(key) == actual.get(key):
        continue
    if key in ("__closure__", "__root_inputs__") and isinstance(expected.get(key), dict) and isinstance(actual.get(key), dict):
        old, new = expected[key], actual[key]
        for name in sorted(set(old) | set(new)):
            if old.get(name) == new.get(name):
                continue
            if name not in old:
                print(f"+ {key}.{name}: {short(new[name])[:200]}")
            elif name not in new:
                print(f"- {key}.{name}: {short(old[name])[:200]}")
            else:
                old_locked = (old[name] or {}).get("locked") or {}
                new_locked = (new[name] or {}).get("locked") or {}
                if old_locked != new_locked:
                    old_rev = old_locked.get("rev", "?")[:12]
                    new_rev = new_locked.get("rev", "?")[:12]
                    print(f"~ {key}.{name}: rev {old_rev} -> {new_rev}")
                else:
                    print(f"~ {key}.{name}: inputs/follows changed (rev unchanged)")
    else:
        print(f"~ {key}: {short(expected.get(key))[:200]} -> {short(actual.get(key))[:200]}")
raise SystemExit(1)
PY
then
  echo >&2
  echo "protected production pins changed:" >&2
  echo "The *-prod / *-legacy-prod pins and their full transitive closure must not" >&2
  echo "move by accident, and flake.nix wiring is part of the snapshot. If this bump" >&2
  echo "is intended, approve it explicitly and commit the new snapshot:" >&2
  echo "  PROD_PINS_APPROVED=1 scripts/check-prod-pins.sh --write" >&2
  echo "  git add flake.lock ci/prod-pins.lock" >&2
  exit 1
fi

echo "protected production pins unchanged"
exit 0
