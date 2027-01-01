#!/usr/bin/env bash
# Verify that a NixOS configuration is safe to build on THIS host, and that
# every derivation in its toplevel graph targets the host's build platform.
#
# On an x86_64 builder a native aarch64 graph (e.g. `.#s-nodus`) has
# buildPlatform aarch64-linux and must not be realised: with binfmt enabled the
# daemon would compile the whole closure under qemu-aarch64 (incident on
# s-sigma 2026-12-27: load ~100, 1175 qemu-aarch64 processes stuck for hours).
# The `<host>-cross-x86_64` variant is the same aarch64 system evaluated with
# buildPlatform x86_64-linux; every derivation in its graph has
# `system = x86_64-linux`.
#
# Usage:
#   scripts/verify-cross-build.sh <flake>#<host-or-nixosConfigurations.attr>
#
# Prints the verified toplevel .drv path on stdout; diagnostics on stderr.
# Exits non-zero if the graph is foreign-built or contains a foreign-system
# derivation.
set -euo pipefail

NIX_BIN=${NIX_BIN:-nix}
JQ_BIN=${JQ_BIN:-jq}

usage() {
  echo "usage: $0 <flake-ref>#<nixosConfigurations attr or host name>" >&2
  exit 2
}

[ "$#" -eq 1 ] || usage
target="$1"
case "$target" in
  *'#'*) ;;
  *) usage ;;
esac
flake_ref="${target%%#*}"
[ -n "$flake_ref" ] || flake_ref="."
raw_attr="${target#*#}"
[ -n "$raw_attr" ] || usage
case "$raw_attr" in
  nixosConfigurations.*) config_attr="$raw_attr" ;;
  *) config_attr="nixosConfigurations.$raw_attr" ;;
esac

current_system="${CROSS_BUILD_HOST_SYSTEM:-$($NIX_BIN eval --impure --raw --expr builtins.currentSystem)}"
host_system="$($NIX_BIN eval --no-write-lock-file --raw "${flake_ref}#${config_attr}.config.nixpkgs.hostPlatform.system")"
build_system="$($NIX_BIN eval --no-write-lock-file --raw "${flake_ref}#${config_attr}.config.nixpkgs.buildPlatform.system")"

if [ "$current_system" = "x86_64-linux" ] && [ "$build_system" != "x86_64-linux" ]; then
  echo "error: refusing to build ${config_attr} on ${current_system}: buildPlatform is ${build_system} (hostPlatform ${host_system})." >&2
  echo "       A native ${host_system} graph would be realised under qemu-aarch64/binfmt." >&2
  if [ "$host_system" = "aarch64-linux" ]; then
    echo "       Use the cross attribute: ${flake_ref}#${raw_attr##*.}-cross-x86_64" >&2
  fi
  exit 1
fi

drv="$($NIX_BIN eval --no-write-lock-file --raw "${flake_ref}#${config_attr}.config.system.build.toplevel.drvPath")"
[ -n "$drv" ] || { echo "error: empty toplevel drvPath for ${config_attr}" >&2; exit 1; }

graph="$($NIX_BIN derivation show -r "$drv")"
summary="$(printf '%s' "$graph" | "$JQ_BIN" -c --arg want "$current_system" '
  (.derivations // .) as $d
  | {
      count: ($d | length),
      builtin: ([$d[].system] | map(select(. == "builtin")) | length),
      systems: ([$d[].system] | unique),
      foreign: ([$d[].system] | unique | map(select(. != $want and . != "builtin")))
    }')"
count="$(printf '%s' "$summary" | "$JQ_BIN" -r .count)"
builtin="$(printf '%s' "$summary" | "$JQ_BIN" -r .builtin)"
foreign="$(printf '%s' "$summary" | "$JQ_BIN" -r '.foreign | join(",")')"

if [ -n "$foreign" ]; then
  echo "error: ${config_attr} on ${current_system} contains foreign-system derivations: ${foreign}" >&2
  printf '%s' "$graph" | "$JQ_BIN" -r --arg want "$current_system" '
    (.derivations // .)
    | to_entries
    | map(select(.value.system != $want and .value.system != "builtin"))
    | .[0:10][]
    | "  \(.key) (\(.value.system))"' >&2
  exit 1
fi

echo "verify-cross-build: ${raw_attr} hostPlatform=${host_system} buildPlatform=${build_system} derivations=${count} platform=${current_system} builtin-fetchurl=${builtin}" >&2
printf '%s\n' "$drv"
