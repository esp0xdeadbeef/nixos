#!/usr/bin/env python3
"""Remove unreferenced entries from an Ollama model store.

`ollama rm` only removes blobs referenced by the manifest of the model being
removed. Staging leftovers (for example `blobs/split-gguf-*` directories from a
failed or obsolete split-GGUF import) and stale metadata have no manifest of
their own, so `services.ollama.syncModels` never reclaims them.

This script scans every manifest under `<models>/manifests` and
`<models>/manifests-v2`, collects the referenced `sha256-...` blob digests, and
deletes anything in `<models>/blobs` and `<models>/metadata` that is not
referenced by any remaining manifest. It is safe to run once the declared
models have been synced; it only removes files with no manager.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import stat
import sys

DIGEST_RE = re.compile(r"sha256:([0-9a-f]{64})")


def referenced_blobs(models_dir: str) -> set[str]:
    refs: set[str] = set()
    for subdir in ("manifests", "manifests-v2"):
        root = os.path.join(models_dir, subdir)
        if not os.path.isdir(root):
            continue
        for dirpath, _dirnames, filenames in os.walk(root):
            for filename in filenames:
                path = os.path.join(dirpath, filename)
                try:
                    with open(path, encoding="utf-8", errors="replace") as manifest:
                        contents = manifest.read()
                except OSError as exc:
                    print(f"warning: cannot read manifest {path}: {exc}", file=sys.stderr)
                    continue
                refs.update(
                    "sha256-" + match.group(1) for match in DIGEST_RE.finditer(contents)
                )
    return refs


def entry_size(path: str) -> int:
    st = os.lstat(path)
    if not stat.S_ISDIR(st.st_mode):
        return st.st_size
    total = 0
    for dirpath, _dirnames, filenames in os.walk(path):
        for filename in filenames:
            try:
                total += os.lstat(os.path.join(dirpath, filename)).st_size
            except FileNotFoundError:
                pass
    return total


def prune_directory(
    root: str, refs: set[str], *, metadata: bool, dry_run: bool
) -> tuple[int, int]:
    removed = 0
    freed = 0
    if not os.path.isdir(root):
        return removed, freed
    for name in sorted(os.listdir(root)):
        if metadata:
            digest = name[: -len(".json")] if name.endswith(".json") else name
        else:
            digest = name
        if digest in refs:
            continue
        path = os.path.join(root, name)
        try:
            size = entry_size(path)
            if dry_run:
                print(f"would remove {path} ({size} bytes)")
            elif os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            else:
                os.unlink(path)
        except FileNotFoundError:
            continue
        removed += 1
        freed += size
        if not dry_run:
            print(f"removed {path} ({size} bytes)")
    return removed, freed


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models_dir", help="Ollama models directory (OLLAMA_MODELS)")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    if not os.path.isdir(args.models_dir):
        print(
            f"error: Ollama models directory does not exist: {args.models_dir}",
            file=sys.stderr,
        )
        return 1

    refs = referenced_blobs(args.models_dir)
    removed = 0
    freed = 0
    for subdir, metadata in (("blobs", False), ("metadata", True)):
        count, size = prune_directory(
            os.path.join(args.models_dir, subdir),
            refs,
            metadata=metadata,
            dry_run=args.dry_run,
        )
        removed += count
        freed += size
    action = "would remove" if args.dry_run else "removed"
    print(
        f"{action} {removed} unreferenced store entries ({freed} bytes) "
        f"from {args.models_dir} using {len(refs)} manifest digests"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
