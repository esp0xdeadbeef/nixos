#!/usr/bin/env bash
# Hermetic etcd snapshot save -> restore -> read-back check.
#
# Uses an ephemeral single-node etcd on loopback, so it proves the restore
# commands documented in docs/backup.md without touching production data.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

if ! command -v etcd >/dev/null 2>&1 || ! command -v etcdutl >/dev/null 2>&1 || ! command -v etcdctl >/dev/null 2>&1; then
  etcd_out=$(nix build --no-link --print-out-paths --no-write-lock-file \
    .#nixosConfigurations.s-k3s-sigma-prod.config.services.etcd.package 2>/dev/null || true)
  if [ -z "$etcd_out" ] || [ ! -d "$etcd_out/bin" ]; then
    echo "etcd binaries not found; run from a nix shell with etcd installed" >&2
    exit 1
  fi
  PATH="$etcd_out/bin:$PATH"
  export PATH
fi

client_url=http://127.0.0.1:32379
peer_url=http://127.0.0.1:32380
tmp=$(mktemp -d /tmp/etcd-restore-test.XXXXXX)
orig_pid=""
restored_pid=""
cleanup() {
  [ -n "$orig_pid" ] && kill "$orig_pid" 2>/dev/null || true
  [ -n "$restored_pid" ] && kill "$restored_pid" 2>/dev/null || true
  wait 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

wait_healthy() {
  local i
  for i in $(seq 1 60); do
    if etcdctl --endpoints="$client_url" --dial-timeout=1s endpoint health >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.5
  done
  echo "etcd did not become healthy" >&2
  return 1
}

start_etcd() {
  local data=$1 state=$2 log=$3
  etcd --name restore-test --data-dir "$data" \
    --listen-client-urls "$client_url" --advertise-client-urls "$client_url" \
    --listen-peer-urls "$peer_url" --initial-advertise-peer-urls "$peer_url" \
    --initial-cluster "restore-test=$peer_url" \
    --initial-cluster-state "$state" --initial-cluster-token restore-test-token \
    >"$log" 2>&1 &
  echo $!
}

orig_pid=$(start_etcd "$tmp/orig" new "$tmp/orig.log")
wait_healthy
etcdctl --endpoints="$client_url" put /k3s-prod-restore-check ok >/dev/null
etcdctl --endpoints="$client_url" snapshot save "$tmp/etcd-snapshot.db" >/dev/null
kill "$orig_pid"
wait "$orig_pid" 2>/dev/null || true
orig_pid=""

etcdutl snapshot restore "$tmp/etcd-snapshot.db" \
  --data-dir "$tmp/restored" \
  --name restore-test \
  --initial-cluster "restore-test=$peer_url" \
  --initial-cluster-token restore-test-token \
  --initial-advertise-peer-urls "$peer_url" >/dev/null

restored_pid=$(start_etcd "$tmp/restored" existing "$tmp/restored.log")
wait_healthy
value=$(etcdctl --endpoints="$client_url" get /k3s-prod-restore-check --print-value-only)
[ "$value" = "ok" ] || {
  echo "restored value mismatch: expected ok" >&2
  exit 1
}
echo "etcd snapshot restore hermetic test passed"
