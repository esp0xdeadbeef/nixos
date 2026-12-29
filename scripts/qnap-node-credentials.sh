#!/usr/bin/env bash
# Provision container-scoped credentials for s-qnap-node onto the qnap-node
# share. Reads the testing-cluster join token and Nebula material from SOPS on
# an operator/worker host (never from QNAP host credentials) and signs the
# node's Nebula host certificate once if it is missing. Prints only status,
# never credential values.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
share=${1:-/mnt/qnap-node}
node_name=${QNAP_NODE_NAME:-s-qnap-node}
node_ip=${QNAP_NODE_IP:-100.68.0.23/24}
creds="$share/credentials"

for bin in sops nebula-cert install; do
  command -v "$bin" >/dev/null || {
    echo "$0: required command not found: $bin" >&2
    exit 2
  }
done

tmp=$(mktemp -d)
chmod 700 "$tmp"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT
umask 077

install_atomic() {
  local src=$1 dst=$2 mode=${3:-0600}
  local part="${dst}.part.$$"
  install -m "$mode" "$src" "$part"
  mv -f "$part" "$dst"
}

install -d -m 0700 "$creds" "$creds/k3s" "$creds/nebula" "$creds/nebula/testing"

sops -d --extract '["k3s/token"]' "$repo_root/secrets/k3s-testing-cluster.yaml" > "$tmp/k3s-token"
[[ -s "$tmp/k3s-token" ]] || { echo "$0: empty testing k3s token" >&2; exit 1; }
install_atomic "$tmp/k3s-token" "$creds/k3s/token"

sops -d --extract '["ca_crt"]' "$repo_root/secrets/nebula-testing-ca.yaml" > "$tmp/nebula-ca.crt"
sops -d --extract '["nebula-testing-lighthouse-endpoint"]' "$repo_root/secrets/s-k3s-sigma-testing.yaml" > "$tmp/lighthouse-endpoint"
[[ -s "$tmp/nebula-ca.crt" ]] || { echo "$0: empty testing Nebula CA" >&2; exit 1; }
[[ -s "$tmp/lighthouse-endpoint" ]] || { echo "$0: empty testing Nebula lighthouse endpoint" >&2; exit 1; }
install_atomic "$tmp/nebula-ca.crt" "$creds/nebula/testing/ca.crt" 0644
install_atomic "$tmp/lighthouse-endpoint" "$creds/nebula/testing/lighthouse-endpoint" 0644

cert="$creds/nebula/testing/host.crt"
key="$creds/nebula/testing/host.key"
if [[ ! -s "$cert" && ! -s "$key" ]]; then
  sops -d --extract '["ca_key"]' "$repo_root/secrets/nebula-testing-ca.yaml" > "$tmp/nebula-ca.key"
  chmod 600 "$tmp/nebula-ca.key"
  nebula-cert sign \
    -ca-crt "$tmp/nebula-ca.crt" \
    -ca-key "$tmp/nebula-ca.key" \
    -name "$node_name" \
    -networks "$node_ip" \
    -out-crt "$tmp/host.crt" \
    -out-key "$tmp/host.key" >/dev/null
  [[ -s "$tmp/host.crt" && -s "$tmp/host.key" ]] || {
    echo "$0: failed to sign Nebula host certificate" >&2
    exit 1
  }
  install_atomic "$tmp/host.key" "$key" 0600
  install_atomic "$tmp/host.crt" "$cert" 0644
elif [[ ! -s "$cert" || ! -s "$key" ]]; then
  echo "$0: incomplete Nebula host identity under $creds/nebula/testing; refusing to overwrite" >&2
  exit 1
fi

echo "qnap-node credentials ready under $creds for $node_name ($node_ip)"
