#!/usr/bin/env bash
set -euo pipefail

# Declarative cleanup for imperative/persisted SSH authorized_keys overrides.
# Store-generated keys (STORE_DIR, built from environment.etc) are authoritative.
# This script only removes a fallback file after confirming the matching
# declarative store key file exists and contains at least one public key.

PERSIST_PATH="${PERSIST_PATH:-/persist}"
STORE_DIR="${STORE_DIR:?STORE_DIR is required}"
ETC_SSH_DIR="${ETC_SSH_DIR:-/etc/ssh}"
HOME_ROOT="${HOME_ROOT:-/home}"
ROOT_HOME="${ROOT_HOME:-/root}"
ROOT_LOGIN_ALLOWED="${ROOT_LOGIN_ALLOWED:-false}"

log() { printf 'ssh-authorized-keys-cleanup: %s\n' "$*"; }
die() { printf 'ssh-authorized-keys-cleanup: error: %s\n' "$*" >&2; exit 1; }
has_key() { [ -f "$1" ] && [ -s "$1" ] && grep -Eq '^(ssh-|ecdsa-|sk-)' "$1"; }

declare -A GENERATED=()
if [ -d "$STORE_DIR" ]; then
  shopt -s nullglob
  for src in "$STORE_DIR"/*; do
    [ -f "$src" ] || continue
    name=$(basename "$src")
    if has_key "$src"; then
      GENERATED["$name"]=1
    fi
  done
  shopt -u nullglob
fi

# Precondition: never remove anything unless at least one declarative login
# key set (deadbeef, or root for root-keyed hosts) is present and non-empty.
if ! has_key "$STORE_DIR/deadbeef" && ! has_key "$STORE_DIR/root"; then
  die "declarative store key files for deadbeef and root are missing or empty; refusing cleanup"
fi

persist_ssh_dir="$PERSIST_PATH/etc/ssh/authorized_keys.d"
live_ssh_dir="$ETC_SSH_DIR/authorized_keys.d"

# Materialize the declarative keys into a persisted /etc/ssh copy when present.
if [ -d "$persist_ssh_dir" ]; then
  for name in "${!GENERATED[@]}"; do
    install -d -m 0755 "$persist_ssh_dir"
    install -m 0644 "$STORE_DIR/$name" "$persist_ssh_dir/$name"
  done
fi

# Remove stale/manual entries from persisted and live authorized_keys.d.
# Never remove a file whose name is a declarative store entry.
for dir in "$persist_ssh_dir" "$live_ssh_dir"; do
  [ -d "$dir" ] || continue
  shopt -s nullglob
  for path in "$dir"/*; do
    name=$(basename "$path")
    [ -n "${GENERATED[$name]:-}" ] && continue
    if [ -e "$path" ] || [ -L "$path" ]; then
      rm -f -- "$path"
      log "removed stale authorized_keys.d entry $dir/$name"
    fi
  done
  shopt -u nullglob
done

remove_authorized_keys_file() {
  local user="$1" path="$2"
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    return 0
  fi
  if ! has_key "$STORE_DIR/$user"; then
    if [ "$user" = "root" ] && [ "$ROOT_LOGIN_ALLOWED" != "true" ]; then
      :
    else
      log "preserving $path: declarative key file for $user is missing or empty"
      return 0
    fi
  fi
  rm -f -- "$path"
  log "removed imperative authorized_keys file $path"
}

shopt -s nullglob
for path in "$PERSIST_PATH"/home/*/.ssh/authorized_keys "$HOME_ROOT"/*/.ssh/authorized_keys; do
  [ -e "$path" ] || [ -L "$path" ] || continue
  user=$(basename "$(dirname "$(dirname "$path")")")
  remove_authorized_keys_file "$user" "$path"
done
shopt -u nullglob

for path in "$PERSIST_PATH/root/.ssh/authorized_keys" "$ROOT_HOME/.ssh/authorized_keys"; do
  [ -e "$path" ] || [ -L "$path" ] || continue
  remove_authorized_keys_file root "$path"
done
