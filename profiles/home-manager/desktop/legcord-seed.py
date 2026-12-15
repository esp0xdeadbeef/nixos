#!/usr/bin/env python3
"""Ensure Equicord's NoDevtoolsWarning plugin is enabled before Legcord starts.

Discord hides its auth token by removing it from localStorage after reading it
into memory, and only writes it back on a clean page unload. Legcord is killed
without that unload on shutdown, so the next boot has no token and shows the
login screen. Equicord's NoDevtoolsWarning plugin disables that token hiding.

The Equicord settings live in Chromium's localStorage LevelDB. We patch the
single `plugins.NoDevtoolsWarning.enabled` flag in place, preserving everything
else. This must run while Legcord is not running (or the LevelDB lock makes it
a no-op).
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path

SETTINGS_KEY = b"_https://discord.com\x00\x01EquicordSettings"
PLUGIN = "NoDevtoolsWarning"


def main() -> int:
    db_path = Path(
        os.environ.get(
            "LEGCORD_LOCAL_STORAGE_DB",
            Path.home() / ".config" / "legcord" / "Local Storage" / "leveldb",
        )
    )
    if not (db_path / "CURRENT").exists():
        return 0

    try:
        import plyvel
    except Exception as exc:  # pragma: no cover - packaging problem
        print(f"[legcord-seed] plyvel unavailable: {exc}", file=sys.stderr)
        return 1

    try:
        db = plyvel.DB(str(db_path), create_if_missing=False)
    except Exception:
        # Usually means Legcord is already running and holds the LevelDB lock.
        return 0

    try:
        raw = db.get(SETTINGS_KEY)
        if raw is None or raw[:1] != b"\x01":
            return 0

        settings = json.loads(raw[1:].decode("utf-8"))
        plugins = settings.setdefault("plugins", {})
        plugin = plugins.setdefault(PLUGIN, {})
        if plugin.get("enabled") is True:
            return 0

        plugin["enabled"] = True
        db.put(
            SETTINGS_KEY,
            b"\x01" + json.dumps(settings, separators=(",", ":")).encode("utf-8"),
        )
        print(f"[legcord-seed] enabled Equicord {PLUGIN}")
        return 0
    finally:
        db.close()


if __name__ == "__main__":
    raise SystemExit(main())
