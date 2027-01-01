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

# Use the host nix-store first: the target system closure is aarch64, so
# executing its nix-store on an x86_64 cross-builder fails with Exec format
# error. The target binary is only a fallback when no host nix-store exists.
nix_store=$(command -v nix-store || true)
if [[ -z "$nix_store" && -x "$system/sw/bin/nix-store" ]]; then
  nix_store="$system/sw/bin/nix-store"
fi
if [[ -z "$nix_store" ]]; then
  echo "$0: nix-store not found on host or in $system" >&2
  exit 1
fi

printf '%s\n' "$system" > "$tmp/system-path"
"$nix_store" -qR "$system" | xargs -r "$nix_store" --export > "$tmp/store-export"
tar -C "$tmp" -czf "$out" system-path store-export
printf '%s\n' "$out"
