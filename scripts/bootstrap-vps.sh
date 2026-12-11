#!/usr/bin/env bash
# Bring a freshly created VPS to "key-only ssh" in one step.
#
# The provider mails a root password that is usually expired on first use, so
# the first login is interactive: the password is changed, a key is installed,
# key-only auth is proven, and only then is password auth disabled. All of that
# happens in a dashboard-managed tmux pane, so the login is visible and can be
# attached to while it runs:
#
#     ./scripts/bootstrap-vps.sh <host-or-address>
#     tmux attach -t vpsbootstrap          # while it runs
#
# The dashboard is fetched with `nix run`, not a local checkout. Override the
# ref with DASHBOARD=github:you/dashboard#dashboard.
#
# See docs/vps-bootstrap.md for the procedure and the three traps it encodes.
#
# The provider password is read with `read -s` and written to a 0600 temp file
# that the pane reads; it is never an argument, never in shell history, and
# never echoed. The replacement password is written to
# ~/.config/<host>-root-password (0600) and printed only as a path.
set -euo pipefail

if [ "$#" -lt 1 ]; then
  echo "usage: $0 <host-or-address>" >&2
  exit 2
fi

VPS_HOST="$1"
DASHBOARD="${DASHBOARD:-github:esp0xdeadbeef/dashboard}"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export VPS_HOST
export VPS_NEW_PASS_FILE="${VPS_NEW_PASS_FILE:-$HOME/.config/$VPS_HOST-root-password}"
export VPS_PUBKEY="${VPS_PUBKEY:-$HOME/.ssh/id_ed25519.pub}"

if [ -n "${VPS_OLD_PASS_FILE:-}" ]; then
  export VPS_OLD_PASS_FILE
  old_file="$VPS_OLD_PASS_FILE"
else
  old_file="$(mktemp "${TMPDIR:-/tmp}/vps-bootstrap.XXXXXX")"
  chmod 600 "$old_file"
  trap 'shred -u "$old_file" 2>/dev/null || rm -f "$old_file"' EXIT
  IFS= read -rsp "root password from the provider mail: " old_pass
  echo
  printf '%s' "$old_pass" > "$old_file"
  unset old_pass
  export VPS_OLD_PASS_FILE="$old_file"
fi

if [ ! -r "$VPS_PUBKEY" ]; then
  echo "$0: public key not readable: $VPS_PUBKEY" >&2
  exit 2
fi

exec nix run "$DASHBOARD" -- \
  --target local "$repo_root/scripts" \
  --session-file "$repo_root/scripts/dashboard/vps-bootstrap.py"
