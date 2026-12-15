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

NEVER TOUCH THE PRODUCTION CLOSURE.  It is not enough to skip nodes whose name contains
`prod`: production inputs point at numbered duplicate nodes (for example a renderer `_7`),
and collapsing that group rewrites the prod reference onto the moving root node (and its
follows chain), which is exactly how a `nix flake update` cross-wired prod to mutable main.
So the script first computes every node reachable from a `*prod*` root input, removes those
nodes from every collapse group, and never rewrites an input inside a protected node.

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


def resolve(nodes, root_inputs, ref):
    """Resolve a lock reference to a node name.

    A string is a direct node reference.  A list is a follows path rooted at the
    lock's root input namespace: `["input", "subinput", ...]`.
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


def prod_closure(lock):
    """Every node reachable from a protected (`*prod*`) root input."""
    nodes = lock.get("nodes") or {}
    root = nodes.get(lock.get("root"), {})
    root_inputs = root.get("inputs") or {}
    stack = []
    for name, ref in root_inputs.items():
        if "prod" not in name:
            continue
        target = resolve(nodes, root_inputs, ref)
        if target:
            stack.append(target)
    seen = set()
    while stack:
        name = stack.pop()
        if not isinstance(name, str) or name in seen or name not in nodes:
            continue
        seen.add(name)
        for value in (nodes[name].get("inputs") or {}).values():
            target = resolve(nodes, root_inputs, value)
            if target:
                stack.append(target)
    return seen


def direct_cycle_nodes(nodes, renames):
    """Return nodes in a direct string-reference cycle after applying renames.

    Nix cannot evaluate a lock with a direct node-reference cycle (for example
    `a` -> `b` -> `a` from collapsing two duplicates that previously sat in a
    two-node ring via distinct `_N` copies); its lock traversal recurses
    forever.  Follows lists are not checked here because Nix resolves those
    through the root namespace.
    """
    graph = {}
    for name, node in nodes.items():
        if name in renames:
            continue
        targets = set()
        for value in (node.get("inputs") or {}).values():
            if isinstance(value, str):
                target = renames.get(value, value)
                if target in nodes and target not in renames:
                    targets.add(target)
        graph[name] = targets

    index = 0
    stack = []
    on_stack = set()
    indices = {}
    lowlinks = {}
    cycle_nodes = set()

    def strongconnect(node):
        nonlocal index
        indices[node] = index
        lowlinks[node] = index
        index += 1
        stack.append(node)
        on_stack.add(node)
        for target in graph.get(node, ()):
            if target not in indices:
                strongconnect(target)
                lowlinks[node] = min(lowlinks[node], lowlinks[target])
            elif target in on_stack:
                lowlinks[node] = min(lowlinks[node], indices[target])
        if lowlinks[node] == indices[node]:
            component = []
            while True:
                item = stack.pop()
                on_stack.discard(item)
                component.append(item)
                if item == node:
                    break
            if len(component) > 1 or node in graph.get(node, ()):
                cycle_nodes.update(component)

    for node in graph:
        if node not in indices:
            strongconnect(node)
    return cycle_nodes


def prune(lock):
    nodes = lock["nodes"]
    protected = prod_closure(lock)
    root_inputs = (nodes.get(lock.get("root")) or {}).get("inputs") or {}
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
        # NEVER TOUCH ANYTHING THE FROZEN PRODUCTION INPUTS RESOLVE TO.  The prod
        # aliases themselves, and every node reachable from them (including the
        # numbered renderer/labs duplicates they reference), must stay at their
        # locked revisions; collapsing them would cross-wire prod onto moving
        # root nodes -- the drift `protected production pins unchanged` exists to
        # prevent.  Collapse only the non-protected members of the repo group among
        # themselves, and never rewrite an input inside a protected node.
        candidates = [n for n in names if n not in protected]
        if len(candidates) < 2:
            continue
        root_refs = set()
        for ref in root_inputs.values():
            root_refs.add(ref if isinstance(ref, str) else ref[0])
        root_refs -= protected
        preferred = [n for n in candidates if n in root_refs]
        if len(preferred) == 1:
            keep = preferred[0]
        else:
            keep = max(
                candidates,
                key=lambda n: (nodes[n].get("locked", {}).get("lastModified") or 0, n),
            )
        for name in candidates:
            if name != keep:
                renames[name] = keep

    # A collapse that would create a direct node-reference cycle makes Nix
    # recurse forever while resolving the lock.  Drop any rename touching such
    # a cycle and re-check until the result is acyclic.
    while renames:
        cyclic = direct_cycle_nodes(nodes, renames)
        if not cyclic:
            break
        bad = {
            name
            for name, keep in renames.items()
            if keep in cyclic or name in cyclic
        }
        if not bad:
            break
        for name in bad:
            del renames[name]

    if not renames:
        return {}, {}

    def rewrite(ref):
        # A string is a node-id reference and may be renamed.  A list is a
        # follows path rooted at the root input namespace (root input names),
        # not node ids, so it must stay untouched.
        if isinstance(ref, str):
            return renames.get(ref, ref)
        return ref

    for name, node in nodes.items():
        if name in protected:
            continue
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
