#!/usr/bin/env python3
"""Collapse duplicate `flake.lock` nodes so one repository is one node.

`nix flake update` moves the node the root flake declares, but a lock accumulates one node
per repository *per distinct revision* every time a follows chain is re-resolved: this
repository's lock held fourteen nodes for `network-renderer-containerlab-linux-backend`,
thirteen of them unreachable from the root input and pinned at four different revisions.
The visible symptom was "nix flake update does nothing": the root declares `_13` at the
current revision, while `network-labs` follows the unsuffixed node at an older one, so the
renderer stayed old no matter how often the update ran.

What it does: groups nodes by (owner, repo) for `github` inputs, keeps ONE node per group,
and rewrites every reference to the dropped ones. The kept node is the one the root's input
resolves to when the root names one; otherwise the one with the newest `lastModified`, which
is the revision the update just resolved to.

  scripts/prune-flake-lock.py flake.lock          rewrite in place, print what moved
  scripts/prune-flake-lock.py --check flake.lock  exit 1 when duplicates exist (CI gate)
"""

import json
import sys


def load(path):
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def identity(node):
    locked = node.get("locked") or {}
    if locked.get("type") != "github":
        return None
    return (locked.get("owner"), locked.get("repo"))


def resolve(nodes, ref):
    """Follow a lock reference (`"name"` or `["name", "input", ...]`) to its node name."""
    head = ref if isinstance(ref, str) else ref[0]
    seen = set()
    while head in nodes and head not in seen:
        seen.add(head)
        inputs = nodes[head].get("inputs") or {}
        nxt = inputs.get(ref[1] if isinstance(ref, list) and len(ref) > 1 else None)
        if not nxt:
            return head
        head = nxt if isinstance(nxt, str) else nxt[0]
    return head


def prune(lock):
    nodes = lock["nodes"]
    groups = {}
    for name, node in nodes.items():
        ident = identity(node)
        if ident is not None:
            groups.setdefault(ident, []).append(name)

    renames = {}
    for ident, names in groups.items():
        if len(names) < 2:
            continue
        repo = ident[1] or ""
        # FLEET REPOSITORIES ONLY. `nixpkgs` deliberately appears many times (a host may pin
        # a different nixpkgs than the flake), so collapsing it would change derivations
        # rather than clean them up.
        if not repo.startswith("network-"):
            continue
        # NEVER TOUCH A FROZEN PRODUCTION ALIAS. `network-compiler-prod`,
        # `network-labs-legacy-prod` and friends exist to hold production at a revision;
        # merging them into the moving nodes is exactly the prod drift this repository
        # guards against (`protected production pins unchanged`).
        if any("prod" in name for name in names):
            continue
        root_refs = set()
        for ref in (nodes.get("root", {}).get("inputs") or {}).values():
            root_refs.add(ref if isinstance(ref, str) else ref[0])
        preferred = [n for n in names if n in root_refs]
        if len(preferred) == 1:
            keep = preferred[0]
        else:
            keep = max(
                names,
                key=lambda n: (nodes[n].get("locked", {}).get("lastModified") or 0, n),
            )
        for name in names:
            if name != keep:
                renames[name] = keep

    if not renames:
        return {}, {}

    def rewrite(ref):
        if isinstance(ref, str):
            return renames.get(ref, ref)
        head = renames.get(ref[0], ref[0])
        return [head] + list(ref[1:])

    for node in nodes.values():
        inputs = node.get("inputs")
        if inputs:
            for key, value in list(inputs.items()):
                inputs[key] = rewrite(value)

    dropped = {}
    for name, keep in renames.items():
        dropped[name] = (keep, (nodes[name].get("locked") or {}).get("rev", "")[:8])
        del nodes[name]
    return renames, dropped


def main(argv):
    check = "--check" in argv
    args = [a for a in argv if not a.startswith("--")]
    if len(args) != 1:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        return 2
    path = args[0]
    lock = load(path)
    renames, dropped = prune(lock)
    if check:
        if renames:
            print(f"{len(renames)} duplicate node(s) in {path}; run this script without --check", file=sys.stderr)
            for name, (keep, rev) in sorted(dropped.items()):
                print(f"  {name} ({rev}) -> {keep}", file=sys.stderr)
            return 1
        print(f"{path}: one node per repository")
        return 0
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(lock, fh, indent=2, sort_keys=True)
        fh.write("\n")
    print(f"{path}: dropped {len(dropped)} duplicate node(s)")
    for name, (keep, rev) in sorted(dropped.items()):
        print(f"  {name} ({rev}) -> {keep}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
