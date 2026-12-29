#!/usr/bin/env bash
# Build the update bundle consumed by lxd-node-updater from an already built
# NixOS system closure. Runs outside the Nix build sandbox because export of
# store paths needs the host store database.
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: $0 <nixos-system-path> [output.tar.gz]" >&2
  exit 2
fi

system=$1
out=${2:-lxd-node-update.tar.gz}

if [[ ! -x "$system/init" ]]; then
  echo "$0: not a NixOS system toplevel: $system" >&2
  exit 1
fi

tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

nix_store="$system/sw/bin/nix-store"
if [[ ! -x "$nix_store" ]]; then
  nix_store=$(command -v nix-store)
fi

printf '%s\n' "$system" > "$tmp/system-path"
"$nix_store" -qR "$system" | xargs -r "$nix_store" --export > "$tmp/store-export"
tar -C "$tmp" -czf "$out" system-path store-export
printf '%s\n' "$out"
