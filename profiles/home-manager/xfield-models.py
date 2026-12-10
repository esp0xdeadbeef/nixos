#!/usr/bin/env python3
"""Print the xfield provider block for pi's models.json, discovered live.

The xfield catalogue changes often, so pinning it in models.json goes stale.
This fetches the endpoint's own /v1/models and emits a ``providers.xfield``
object that the home-manager activation merges into pi's models.json. The only
maintained thing is how to read the catalogue, not the catalogue itself.

Only text-in / text-out chat models are emitted; the image and video endpoints
(pinkcherry, minimax-h3-*, krea2, qwen-image-edit) are not chat models and
cannot be selected for a coding session.

The API key is read from XFIELD_API_KEY (exported from the xfield-api sops
secret). The request is retried a few times because activation can run while
resolvconf/NetworkManager are still settling after a switch. On any failure the
script prints an empty object and exits 0 so a network blip degrades to "no
xfield models" rather than failing the whole home-manager generation; the
pi-models-refresh timer picks the catalogue up once DNS is back.

Usage: xfield-models.py            # print {"providers": {"xfield": {...}}}
"""

from __future__ import annotations

import json
import os
import sys
import time
import urllib.request

BASE_URL = "https://xfield.cloud.brutal.ai/api/v1"
TIMEOUT = 20


def per_million(value: str | None) -> float:
    try:
        return float(value or 0) * 1_000_000
    except (TypeError, ValueError):
        return 0.0


def thinking_level_map(model: dict) -> dict[str, str | None] | None:
    reasoning = model.get("reasoning") or {}
    mapping = reasoning.get("effort_mapping")
    if not mapping:
        return None
    out: dict[str, str | None] = {}
    mandatory = bool(reasoning.get("mandatory"))
    for level in ("off", "minimal", "low", "medium", "high", "xhigh", "max"):
        if level == "off":
            out["off"] = None if mandatory else "none"
            continue
        out[level] = mapping.get(level)
    for level in ("xhigh", "max"):
        if not mapping.get(level):
            out.pop(level, None)
    return out


def to_chat_model(model: dict) -> dict | None:
    model_id = model.get("id")
    if not model_id:
        return None

    xf = model.get("xfield") or {}
    if xf.get("kind") and xf["kind"] != "text":
        return None
    arch = model.get("architecture") or {}
    outputs = arch.get("output_modalities") or ["text"]
    if "text" not in outputs or any(o in ("image", "video") for o in outputs):
        return None

    inputs = arch.get("input_modalities") or ["text"]
    input_modalities = ["text", "image"] if "image" in inputs else ["text"]

    top = model.get("top_provider") or {}
    pricing = model.get("pricing") or {}
    context_window = model.get("context_length") or top.get("context_length") or 128000
    max_tokens = (xf.get("defaults") or {}).get("max_tokens") or top.get("max_completion_tokens") or 8192

    chat = {
        "id": model_id,
        "name": model.get("name") or model_id,
        "reasoning": bool((xf.get("capabilities") or {}).get("thinking") or model.get("reasoning")),
        "input": input_modalities,
        "contextWindow": context_window,
        "cost": {
            "input": per_million(pricing.get("prompt")),
            "output": per_million(pricing.get("completion")),
            "cacheRead": per_million(pricing.get("input_cache_read")),
            "cacheWrite": per_million(pricing.get("prompt")),
        },
    }

    if any(o in ("image",) for o in inputs):
        chat["inputLimits"] = {
            "images": {
                "maxPerMessage": (xf.get("capabilities") or {}).get("images_per_message") or 1,
            }
        }

    level_map = thinking_level_map(model)
    if chat["reasoning"] and level_map:
        chat["thinkingLevelMap"] = level_map

    return chat


def main() -> int:
    key = os.environ.get("XFIELD_API_KEY", "").strip()
    empty = {"providers": {}}
    if not key:
        json.dump(empty, sys.stdout)
        print()
        return 0

    request = urllib.request.Request(
        f"{BASE_URL}/models",
        headers={"Authorization": f"Bearer {key}"},
    )
    attempts = 3
    for attempt in range(attempts):
        try:
            with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
                payload = json.load(response)
            break
        except Exception as exc:  # noqa: BLE001 - activation must not fail on a blip
            if attempt == attempts - 1:
                print(f"xfield-models: discovery failed: {exc}", file=sys.stderr)
                json.dump(empty, sys.stdout)
                print()
                return 0
            time.sleep(2)

    models = [m for m in (to_chat_model(x) for x in payload.get("data", [])) if m]
    if not models:
        json.dump(empty, sys.stdout)
        print()
        return 0

    provider = {
        "name": "XField",
        "api": "openai-completions",
        "baseUrl": BASE_URL,
        "apiKey": "$XFIELD_API_KEY",
        "authHeader": True,
        "models": models,
    }
    json.dump({"providers": {"xfield": provider}}, sys.stdout, indent=2)
    print()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
