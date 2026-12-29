#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/profiles/nixos/ssh/authorized-keys-cleanup.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

key1='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeReplacementKeyForTest00000000000000000001 deadbeef@store'
key2='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeReplacementKeyForTest00000000000000000002 nix-ssh@store'

make_case() {
  local name="$1"
  local root="$tmp/$name"
  mkdir -p "$root/store" "$root/persist/etc/ssh/authorized_keys.d" \
    "$root/persist/home/deadbeef/.ssh" "$root/persist/root/.ssh" \
    "$root/etc/ssh/authorized_keys.d" "$root/home/deadbeef/.ssh" "$root/root/.ssh"
  printf '%s\n' "$key1" > "$root/store/deadbeef"
  printf '%s\n' "$key2" > "$root/store/nix-ssh"

  printf '%s\n%s\n' "$key1" 'ssh-ed25519 AAAA-manual deadbeef@manual' > "$root/persist/etc/ssh/authorized_keys.d/deadbeef"
  printf '%s\n' "$key2" > "$root/persist/etc/ssh/authorized_keys.d/nix-ssh"
  printf '%s\n' 'ssh-ed25519 AAAA-stale backup' > "$root/persist/etc/ssh/authorized_keys.d/nix-ssh.bak-1"
  printf '%s\n' 'ssh-ed25519 AAAA-manual stale-user' > "$root/persist/etc/ssh/authorized_keys.d/stale-user"
  cp -a "$root/persist/etc/ssh/authorized_keys.d/." "$root/etc/ssh/authorized_keys.d/"

  printf '%s\n' 'ssh-ed25519 AAAA-manual user' > "$root/persist/home/deadbeef/.ssh/authorized_keys"
  cp "$root/persist/home/deadbeef/.ssh/authorized_keys" "$root/home/deadbeef/.ssh/authorized_keys"
  printf '%s\n' 'ssh-ed25519 AAAA-manual root' > "$root/persist/root/.ssh/authorized_keys"
  cp "$root/persist/root/.ssh/authorized_keys" "$root/root/.ssh/authorized_keys"
  printf '%s\n' "$root"
}

run_cleanup() {
  local root="$1" root_login="$2"
  PERSIST_PATH="$root/persist" \
  STORE_DIR="$root/store" \
  ETC_SSH_DIR="$root/etc/ssh" \
  HOME_ROOT="$root/home" \
  ROOT_HOME="$root/root" \
  ROOT_LOGIN_ALLOWED="$root_login" \
    bash "$script"
}

# Case 1: generated keys are kept/re-materialized, stale and home overrides removed.
root="$(make_case clean)"
run_cleanup "$root" false >/dev/null
test ! -e "$root/persist/etc/ssh/authorized_keys.d/nix-ssh.bak-1"
test ! -e "$root/persist/etc/ssh/authorized_keys.d/stale-user"
test ! -e "$root/etc/ssh/authorized_keys.d/nix-ssh.bak-1"
test ! -e "$root/etc/ssh/authorized_keys.d/stale-user"
test -f "$root/persist/etc/ssh/authorized_keys.d/deadbeef"
test "$(wc -l < "$root/persist/etc/ssh/authorized_keys.d/deadbeef")" -eq 1
cmp -s "$root/store/deadbeef" "$root/persist/etc/ssh/authorized_keys.d/deadbeef"
cmp -s "$root/store/nix-ssh" "$root/persist/etc/ssh/authorized_keys.d/nix-ssh"
test ! -e "$root/persist/home/deadbeef/.ssh/authorized_keys"
test ! -e "$root/home/deadbeef/.ssh/authorized_keys"
test ! -e "$root/persist/root/.ssh/authorized_keys"
test ! -e "$root/root/.ssh/authorized_keys"

# Case 2: missing declarative deadbeef key aborts before deleting anything.
root="$(make_case missing-store)"
rm "$root/store/deadbeef"
if run_cleanup "$root" false >/dev/null 2>&1; then
  echo "expected failure when declarative deadbeef key is missing" >&2
  exit 1
fi
test -f "$root/persist/home/deadbeef/.ssh/authorized_keys"
test -f "$root/persist/root/.ssh/authorized_keys"
test -f "$root/persist/etc/ssh/authorized_keys.d/nix-ssh.bak-1"

# Case 3: root override is preserved only when root login is enabled and no
# declarative root key exists.
root="$(make_case root-allowed)"
run_cleanup "$root" true >/dev/null
test -f "$root/persist/root/.ssh/authorized_keys"
test -f "$root/root/.ssh/authorized_keys"
test ! -e "$root/persist/home/deadbeef/.ssh/authorized_keys"

# Case 4: a non-deadbeef user without declarative keys is never stripped.
root="$(make_case other-user)"
mkdir -p "$root/persist/home/alice/.ssh" "$root/home/alice/.ssh"
printf '%s\n' 'ssh-ed25519 AAAA-other alice@manual' > "$root/persist/home/alice/.ssh/authorized_keys"
cp "$root/persist/home/alice/.ssh/authorized_keys" "$root/home/alice/.ssh/authorized_keys"
run_cleanup "$root" false >/dev/null
test -f "$root/persist/home/alice/.ssh/authorized_keys"
test -f "$root/home/alice/.ssh/authorized_keys"
test ! -e "$root/persist/home/deadbeef/.ssh/authorized_keys"

# Case 5: root-keyed host without a deadbeef store key still cleans root files
# and stale authorized_keys.d entries, while preserving an unkeyed user's file.
root="$(make_case root-only)"
rm "$root/store/deadbeef"
printf '%s\n' "$key1" > "$root/store/root"
printf '%s\n' 'ssh-ed25519 AAAA-manual root' > "$root/persist/root/.ssh/authorized_keys"
cp "$root/persist/root/.ssh/authorized_keys" "$root/root/.ssh/authorized_keys"
printf '%s\n' 'ssh-ed25519 AAAA-manual deadbeef' > "$root/persist/home/deadbeef/.ssh/authorized_keys"
cp "$root/persist/home/deadbeef/.ssh/authorized_keys" "$root/home/deadbeef/.ssh/authorized_keys"
run_cleanup "$root" true >/dev/null
test ! -e "$root/persist/root/.ssh/authorized_keys"
test ! -e "$root/root/.ssh/authorized_keys"
test -f "$root/persist/home/deadbeef/.ssh/authorized_keys"
test -f "$root/home/deadbeef/.ssh/authorized_keys"
test ! -e "$root/persist/etc/ssh/authorized_keys.d/nix-ssh.bak-1"

echo "ssh-authorized-keys-cleanup selftest: ok"
