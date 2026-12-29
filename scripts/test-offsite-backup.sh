#!/usr/bin/env bash
# Hermetic offsite snapshot flow: age-encrypt -> authenticated rsync push ->
# ciphertext-only on receiver -> operator age decrypt/read-back.
set -euo pipefail

for cmd in age age-keygen rsync openssl; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "missing required command: $cmd" >&2
    exit 1
  }
done

tmp=$(mktemp -d /tmp/offsite-backup-test.XXXXXX)
daemon_pid=""
cleanup() {
  [ -n "$daemon_pid" ] && kill "$daemon_pid" 2>/dev/null || true
  wait 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

mkdir -p "$tmp/src" "$tmp/root" "$tmp/decrypted"
age-keygen -o "$tmp/age.key" >/dev/null 2>&1
pub=$(age-keygen -y "$tmp/age.key")
printf 'etcd-snapshot-payload\n' > "$tmp/snap.db"
age -r "$pub" -o "$tmp/src/snap.db.age" "$tmp/snap.db"

password=$(openssl rand -hex 16)
printf 'offsite-k3s:%s\n' "$password" > "$tmp/secrets"
printf '%s' "$password" > "$tmp/passfile"
chmod 600 "$tmp/secrets" "$tmp/passfile"
cat > "$tmp/rsyncd.conf" <<CONF
pid file = $tmp/rsyncd.pid
port = 48732
address = 127.0.0.1
use chroot = no
[k3s]
path = $tmp/root
read only = no
write only = yes
list = no
auth users = offsite-k3s
secrets file = $tmp/secrets
strict modes = yes
CONF
rsync --daemon --no-detach --config="$tmp/rsyncd.conf" >"$tmp/rsyncd.log" 2>&1 &
daemon_pid=$!
for _ in $(seq 1 50); do
  [ -s "$tmp/rsyncd.pid" ] && break
  sleep 0.1
done

rsync -rt --chmod=D700,F600 --password-file="$tmp/passfile" \
  "$tmp/src/" "rsync://offsite-k3s@127.0.0.1:48732/k3s/test-src/"

target="$tmp/root/test-src/snap.db.age"
[ -f "$target" ] || { echo "offsite push did not create encrypted snapshot" >&2; exit 1; }
if grep -q etcd-snapshot-payload "$target"; then
  echo "offsite receiver has plaintext snapshot" >&2
  exit 1
fi
age -d -i "$tmp/age.key" -o "$tmp/decrypted/snap.db" "$target"
cmp -s "$tmp/snap.db" "$tmp/decrypted/snap.db" || {
  echo "decrypted snapshot does not match source" >&2
  exit 1
}
echo "offsite backup hermetic test passed"
