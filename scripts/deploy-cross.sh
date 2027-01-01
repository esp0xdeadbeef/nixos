#!/usr/bin/env bash
# One-shot cross-build deploy wrapper for an x86_64 builder.
#
# Runs verify-cross-build.sh first (rejecting a native aarch64 graph and any
# foreign-system derivation), then invokes nixos-rebuild ONCE with
# `--no-reexec` and `_NIXOS_REBUILD_REEXEC=1`.
#
# Why --no-reexec: nixos-rebuild-ng re-execs into the built system's
# `config.system.build.nixos-rebuild`, which for an aarch64 target is an
# aarch64 binary even when the graph was cross-built on x86_64. On an x86_64
# builder that exec runs under qemu-aarch64 (or fails with Exec format error).
# It checks `_NIXOS_REBUILD_REEXEC`, NOT `NIXOS_REBUILD_REEXEC_ENV`; passing
# `--no-reexec` avoids the env-var trap entirely.
#
# There is deliberately no retry/reboot loop here: a failed deploy exits
# non-zero for the operator to inspect.
#
# Usage:
#   scripts/deploy-cross.sh <boot|switch|test|build|dry-build|dry-activate> \
#     <flake>#<host> [nixos-rebuild args...]
set -euo pipefail

NIXOS_REBUILD_BIN=${NIXOS_REBUILD_BIN:-nixos-rebuild}

usage() {
  echo "usage: $0 <boot|switch|test|build|dry-build|dry-activate> <flake>#<host> [nixos-rebuild args...]" >&2
  exit 2
}

[ "$#" -ge 2 ] || usage
action="$1"
target="$2"
shift 2
case "$action" in
  boot | switch | test | build | dry-build | dry-activate) ;;
  *) usage ;;
esac

if [ -n "${NIXOS_REBUILD_REEXEC_ENV:-}" ]; then
  echo "error: NIXOS_REBUILD_REEXEC_ENV is not read by nixos-rebuild-ng; it checks _NIXOS_REBUILD_REEXEC." >&2
  echo "       Unset NIXOS_REBUILD_REEXEC_ENV; this wrapper passes --no-reexec (and sets _NIXOS_REBUILD_REEXEC=1)." >&2
  exit 2
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
drv="$("$script_dir/verify-cross-build.sh" "$target")"
echo "deploy-cross: verified toplevel drv ${drv}; running nixos-rebuild ${action} --flake ${target} --no-reexec $*" >&2

export _NIXOS_REBUILD_REEXEC=1
exec "$NIXOS_REBUILD_BIN" "$action" --flake "$target" --no-reexec "$@"
