#!/usr/bin/env bash
set -euo pipefail

# Validate the SSH trust manifest and its public key files.
#
# The manifest is the source of truth for every consumer (library/ssh-keys.nix).
# A malformed entry, a missing/duplicate key, an unreferenced key file, or a
# stale sops age anchor would silently change who can log in or decrypt secrets;
# this check makes those failures loud at commit time.
#
# Usage:
#   scripts/check-ssh-keys.sh          # validate the current tree
#   scripts/check-ssh-keys.sh --staged # pre-commit hook (same tree semantics)

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

manifest="ssh-keys/manifest.json"
key_root="ssh-keys/deadbeef"

[ -f "$manifest" ] || { echo "[ssh-keys] missing $manifest" >&2; exit 1; }

python3 - "$manifest" "$key_root" <<'PY'
import json
import re
import sys
from pathlib import Path

manifest_path = Path(sys.argv[1])
key_root = Path(sys.argv[2])
data = json.loads(manifest_path.read_text())
errors: list[str] = []

if data.get("version") != 1:
    errors.append("manifest version must be 1")

entries = data.get("identities")
if not isinstance(entries, dict) or not entries:
    errors.append("manifest must contain a non-empty 'identities' object")
    entries = {}

seen_material: dict[str, str] = {}
referenced: set[Path] = set()
pub_re = re.compile(r"^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)) [A-Za-z0-9+/=]+(?:\s.*)?$")

for identity, entry in entries.items():
    if not isinstance(identity, str) or not identity or identity.startswith("/") or ".." in Path(identity).parts:
        errors.append(f"unsafe identity name: {identity!r}")
        continue
    if not isinstance(entry, dict):
        errors.append(f"{identity}: entry must be an object")
        continue
    for slot in ("active", "pending", "previous"):
        value = entry.get(slot)
        if value is None:
            if slot == "active":
                errors.append(f"{identity}: active generation is required")
            continue
        if not isinstance(value, str) or not value:
            errors.append(f"{identity}: {slot} must be a non-empty string or null")
            continue
        pub = key_root / identity / f"{value}.pub"
        referenced.add(pub)
        if not pub.is_file():
            errors.append(f"{identity}: missing public key {pub}")
            continue
        lines = [line for line in pub.read_text().splitlines() if line]
        if len(lines) != 1 or not pub_re.match(lines[0]):
            errors.append(f"{identity}: {pub} is not exactly one valid OpenSSH public key")
            continue
        parts = lines[0].split()
        material = f"{parts[0]} {parts[1]}"
        other = seen_material.get(material)
        if other and other != f"{identity}:{value}":
            errors.append(f"{identity}:{value} duplicates public key material of {other}")
        seen_material[material] = f"{identity}:{value}"
    active = entry.get("active")
    pending = entry.get("pending")
    previous = entry.get("previous")
    ids = [x for x in (active, pending, previous) if isinstance(x, str)]
    if len(ids) != len(set(ids)):
        errors.append(f"{identity}: active/pending/previous contain duplicate generation ids")
    if active and pending and active == pending:
        errors.append(f"{identity}: active and pending are the same generation")
    if "githubAccount" in entry:
        account = entry.get("githubAccount")
        if not isinstance(account, str) or not re.match(r"^[A-Za-z0-9_.-]+$", account):
            errors.append(f"{identity}: githubAccount must be a GitHub login string")

# Reject orphaned key files: every checked-in identity key must be declared.
for pub in sorted(key_root.glob("*/*.pub")) + sorted(key_root.glob("*/*/*.pub")):
    if "builder-cache" in pub.parts:
        continue
    # The glob above also catches nested identities; only treat directories
    # with a manifest identity prefix as identity key files.
    rel = pub.relative_to(key_root)
    if len(rel.parts) < 2:
        continue
    if pub not in referenced:
        errors.append(f"orphaned public key file not referenced by manifest: {pub}")

if errors:
    for error in errors:
        print(f"[ssh-keys] {error}", file=sys.stderr)
    sys.exit(1)
PY

# Verify each manifest identity has a valid key file and, when ssh-to-age is
# available, that any declared age anchor still corresponds to the active key.
tmp_keys="$(mktemp)"
trap 'rm -f "$tmp_keys"' EXIT
python3 - "$manifest" "$key_root" <<'PY' > "$tmp_keys"
import json
import sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text())
key_root = Path(sys.argv[2])
for identity, entry in sorted(manifest["identities"].items()):
    for slot in ("active", "pending", "previous"):
        key_id = entry.get(slot)
        if key_id:
            print(f"{identity}\t{slot}\t{key_root / identity / (key_id + '.pub')}")
PY

if command -v ssh-to-age >/dev/null 2>&1; then
  while IFS=$'\t' read -r identity slot pub; do
    [ "$slot" = "active" ] || continue
    age="$(ssh-to-age -i "$pub" 2>/dev/null || true)"
    [ -n "$age" ] || { echo "[ssh-keys] ssh-to-age failed for $pub" >&2; exit 1; }
    if ! grep -Eq -- "- &[A-Za-z0-9._-]+ ${age}\$" .sops.yaml; then
      # Not every login key backs a sops age identity (remote-builder and
      # admin keys intentionally do not).  Only fail when the manifest says it
      # should back one.
      if python3 - "$manifest" "$identity" <<'PY'
import json, sys
manifest = json.loads(open(sys.argv[1]).read())
entry = manifest["identities"][sys.argv[2]]
raise SystemExit(0 if entry.get("ageAnchors") else 1)
PY
      then
        echo "[ssh-keys] $identity: active key has ageAnchors but no matching .sops.yaml anchor (${age})" >&2
        exit 1
      fi
    fi
  done < "$tmp_keys"
fi

echo "[ssh-keys] manifest and public keys ok"
