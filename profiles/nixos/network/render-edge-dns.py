#!/usr/bin/env python3
"""Render one dedicated per-overlay Unbound config from SOPS context routes."""
from __future__ import annotations

import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
import edge_routes  # noqa: E402


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True)
    parser.add_argument("--overlay", required=True)
    parser.add_argument("--routes", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--manifest", required=True)
    args = parser.parse_args(argv)
    try:
        try:
            with open(args.config, encoding="utf-8") as handle:
                cfg = json.load(handle)
        except OSError as exc:
            edge_routes.fail(f"edge DNS config is not readable: {exc}")
        except json.JSONDecodeError as exc:
            edge_routes.fail(f"edge DNS config is not valid JSON: {exc}")
        routes = edge_routes.load_json_document(args.routes, "context_edge_routes secret")
        text, manifest = edge_routes.build_unbound_config(cfg, args.overlay, routes)
        edge_routes.write_text_atomic(args.out, text, 0o640)
        edge_routes.write_text_atomic(args.manifest, json.dumps(manifest, indent=2, sort_keys=True) + "\n", 0o644)
    except BaseException:
        # Never leave a stale config behind for the resolver to start with.
        for path in (args.out, args.manifest):
            try:
                os.unlink(path)
            except OSError:
                pass
        raise
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
