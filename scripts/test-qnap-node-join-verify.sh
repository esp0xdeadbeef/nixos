#!/usr/bin/env bash
# Hermetic contract test for scripts/qnap-node-join-verify.sh.
# Fakes the share mount, mountinfo, ip and systemctl so the node-side and
# cluster-side join assertions can be exercised without the QNAP host.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
verify="$repo_root/scripts/qnap-node-join-verify.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

share="$tmp/mnt-qnap-node"
creds="$share/credentials"

setup_share() {
  rm -rf "$share"
  mkdir -p "$creds/k3s" "$creds/nebula/testing"
  printf 'token\n' >"$creds/k3s/token"
  printf 'ca\n' >"$creds/nebula/testing/ca.crt"
  printf 'cert\n' >"$creds/nebula/testing/host.crt"
  printf 'key\n' >"$creds/nebula/testing/host.key"
  printf '100.68.0.20:4247\n' >"$creds/nebula/testing/lighthouse-endpoint"
}

# mountinfo: the share plus benign system mounts only.
cat >"$tmp/mountinfo-clean" <<EOF
1 0 0:1 / / rw - ext4 /dev/root rw
2 1 0:2 / /nix/store rw - ext4 /dev/root rw
3 1 0:3 / $share rw - nfs qnap-node rw
EOF

# mountinfo: a forbidden QNAP host directory leaked in.
cat >"$tmp/mountinfo-bad" <<EOF
1 0 0:1 / / rw - ext4 /dev/root rw
3 1 0:3 / $share rw - nfs qnap-node rw
4 1 0:4 / /mnt/homes rw - nfs homes rw
EOF

setup_share

cat >"$tmp/kubectl-ready" <<'SH'
#!/bin/sh
case "$*" in
  *"get node"*) printf 'True'; exit 0 ;;
esac
exit 0
SH
cat >"$tmp/kubectl-missing" <<'SH'
#!/bin/sh
exit 1
SH
cat >"$tmp/kubectl-notready" <<'SH'
#!/bin/sh
case "$*" in
  *"get node"*) printf 'False'; exit 0 ;;
esac
exit 0
SH
chmod +x "$tmp/kubectl-ready" "$tmp/kubectl-missing" "$tmp/kubectl-notready"

pass=0
check() { # description, expected-rc, command...
  local desc=$1 want=$2; shift 2
  local got=0
  "$@" >"$tmp/out" 2>&1 || got=$?
  if [ "$got" -ne "$want" ]; then
    echo "FAIL: $desc (want rc=$want got rc=$got)" >&2
    cat "$tmp/out" >&2
    exit 1
  fi
  pass=$((pass + 1))
}

# Node-side: clean share + Ready cluster passes (local and cluster assertion).
check "node passes with clean mounts and Ready node" 0 \
  env QNAP_SHARE_MOUNT="$share" QNAP_MOUNTINFO="$tmp/mountinfo-clean" \
      QNAP_MOUNTPOINT_BIN=true QNAP_IP_BIN=true QNAP_SYSTEMCTL_BIN=true \
      KUBECTL="$tmp/kubectl-ready" bash "$verify" --node
grep -q 'PASS' "$tmp/out"

# Node-side: a forbidden host directory mount fails.
check "node rejects leaked /homes mount" 1 \
  env QNAP_SHARE_MOUNT="$share" QNAP_MOUNTINFO="$tmp/mountinfo-bad" \
      QNAP_MOUNTPOINT_BIN=true QNAP_IP_BIN=true QNAP_SYSTEMCTL_BIN=true \
      KUBECTL="$tmp/kubectl-missing" bash "$verify" --node
grep -q 'forbidden host path' "$tmp/out"

# Node-side: missing share credential fails closed.
rm -f "$creds/k3s/token"
check "node rejects missing k3s token" 1 \
  env QNAP_SHARE_MOUNT="$share" QNAP_MOUNTINFO="$tmp/mountinfo-clean" \
      QNAP_MOUNTPOINT_BIN=true QNAP_IP_BIN=true QNAP_SYSTEMCTL_BIN=true \
      KUBECTL="$tmp/kubectl-missing" bash "$verify" --node
grep -q 'missing or unreadable share credential' "$tmp/out"
setup_share

# Node-side: share not mounted fails.
check "node rejects unmounted share" 1 \
  env QNAP_SHARE_MOUNT="$share" QNAP_MOUNTINFO="$tmp/mountinfo-clean" \
      QNAP_MOUNTPOINT_BIN=false QNAP_IP_BIN=true QNAP_SYSTEMCTL_BIN=true \
      KUBECTL="$tmp/kubectl-missing" bash "$verify" --node
grep -q 'is not mounted' "$tmp/out"

# Node-side: QNAP host dir exposed on the share fails.
mkdir -p "$share/homes"
check "node rejects QNAP homes dir on share" 1 \
  env QNAP_SHARE_MOUNT="$share" QNAP_MOUNTINFO="$tmp/mountinfo-clean" \
      QNAP_MOUNTPOINT_BIN=true QNAP_IP_BIN=true QNAP_SYSTEMCTL_BIN=true \
      KUBECTL="$tmp/kubectl-missing" bash "$verify" --node
grep -q 'QNAP host directory exposed' "$tmp/out"
rmdir "$share/homes"

# Node-side: unready cluster without the strict flag still reports local PASS.
check "node reports local PASS when cluster not Ready (non-strict)" 0 \
  env QNAP_SHARE_MOUNT="$share" QNAP_MOUNTINFO="$tmp/mountinfo-clean" \
      QNAP_MOUNTPOINT_BIN=true QNAP_IP_BIN=true QNAP_SYSTEMCTL_BIN=true \
      KUBECTL="$tmp/kubectl-notready" bash "$verify" --node
grep -q 'run --cluster' "$tmp/out"

# Node-side: strict mode fails when the node is not Ready.
check "node strict mode rejects non-Ready node" 1 \
  env QNAP_SHARE_MOUNT="$share" QNAP_MOUNTINFO="$tmp/mountinfo-clean" \
      QNAP_MOUNTPOINT_BIN=true QNAP_IP_BIN=true QNAP_SYSTEMCTL_BIN=true \
      KUBECTL="$tmp/kubectl-notready" QNAP_JOIN_REQUIRE_CLUSTER=1 bash "$verify" --node
grep -q 'not Ready according to kubectl' "$tmp/out"

# Cluster-side: Ready node passes; missing / non-Ready nodes fail.
check "cluster passes Ready node" 0 \
  env KUBECTL="$tmp/kubectl-ready" bash "$verify" --cluster
grep -q 'PASS (node s-qnap-node Ready)' "$tmp/out"
check "cluster rejects unregistered node" 1 \
  env KUBECTL="$tmp/kubectl-missing" bash "$verify" --cluster
grep -q 'not registered in the cluster' "$tmp/out"
check "cluster rejects non-Ready node" 1 \
  env KUBECTL="$tmp/kubectl-notready" bash "$verify" --cluster
grep -q 'registered but not Ready' "$tmp/out"

# Unknown mode is a usage error.
check "unknown mode is usage error" 2 bash "$verify" --bogus

echo "test-qnap-node-join-verify: PASS ($pass assertions)"
