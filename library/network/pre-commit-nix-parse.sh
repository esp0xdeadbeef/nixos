#!/usr/bin/env bash
# Shared pre-commit Nix parse check for network-* repositories.
#
# Committed Nix style is the leading-comma form; the hook verifies every staged
# `.nix` file parses and never rewrites the author's formatting.
set -euo pipefail

mapfile -t changed < <(git diff --cached --name-only --diff-filter=ACMR | grep '\.nix$' || true)
[ ${#changed[@]} -eq 0 ] && exit 0

if ! command -v nix-instantiate >/dev/null 2>&1; then
  echo "[hook] nix-instantiate not found; skipping Nix parse check" >&2
  exit 0
fi

echo "[hook] parsing staged nix files..."
for f in "${changed[@]}"; do
  [ -f "$f" ] || continue
  nix-instantiate --parse "$f" >/dev/null
done
echo "[hook] done"
