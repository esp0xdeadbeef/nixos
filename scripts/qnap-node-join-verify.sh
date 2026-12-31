#!/usr/bin/env bash
# Live node-join verification for s-qnap-node.
#   qnap-node-join-verify.sh --node     run inside the LXD container
#   qnap-node-join-verify.sh --cluster  run on a testing k3s control-plane server
# Never prints credential values.
set -euo pipefail

mode=${1:---node}
node_name=${QNAP_NODE_NAME:-s-qnap-node}
share=${QNAP_SHARE_MOUNT:-/mnt/qnap-node}
creds="$share/credentials"
# Input seams for the hermetic self-test; default to the real system.
mountinfo=${QNAP_MOUNTINFO:-/proc/self/mountinfo}
MOUNTPOINT_BIN=${QNAP_MOUNTPOINT_BIN:-mountpoint}
IP_BIN=${QNAP_IP_BIN:-ip}
SYSTEMCTL_BIN=${QNAP_SYSTEMCTL_BIN:-systemctl}

fail() {
  echo "qnap-node-join-verify: FAIL: $*" >&2
  exit 1
}

detect_kubectl() {
  if [ -n "${KUBECTL:-}" ]; then
    printf '%s\n' "$KUBECTL"
  elif command -v kubectl >/dev/null 2>&1; then
    printf '%s\n' kubectl
  elif command -v k3s >/dev/null 2>&1; then
    printf '%s\n' "k3s kubectl"
  elif [ -x /run/current-system/sw/bin/k3s ]; then
    printf '%s\n' "/run/current-system/sw/bin/k3s kubectl"
  else
    return 1
  fi
}

check_cluster_ready() {
  local kc status
  kc=$(detect_kubectl) || return 1
  # shellcheck disable=SC2086
  status=$($kc get node "$node_name" -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.status}{end}' 2>/dev/null || true)
  [ "$status" = "True" ]
}

case "$mode" in
  --node)
    "$MOUNTPOINT_BIN" -q "$share" || fail "$share is not mounted"
    while IFS= read -r line; do
      target=$(printf '%s\n' "$line" | awk '{print $5}')
      case "$target" in
        "$share" | "$share"/* | / | /nix/store) continue ;;
      esac
      if printf '%s\n' "$target" | grep -Eq '^/(home|share|Public|Container|QTS)|/mnt/(homes|Public|Container|QTS)'; then
        fail "forbidden host path mounted at $target"
      fi
    done < "$mountinfo"

    for f in \
      "$creds/k3s/token" \
      "$creds/nebula/testing/ca.crt" \
      "$creds/nebula/testing/host.crt" \
      "$creds/nebula/testing/host.key" \
      "$creds/nebula/testing/lighthouse-endpoint"; do
      [ -r "$f" ] && [ -s "$f" ] || fail "missing or unreadable share credential $f"
    done
    [ ! -e "$share/homes" ] && [ ! -e "$share/Public" ] && [ ! -e "$share/Container" ] \
      || fail "QNAP host directory exposed on the share mount"

    "$IP_BIN" link show nebula.testing >/dev/null 2>&1 || fail "nebula.testing interface is not up"
    "$SYSTEMCTL_BIN" is-active --quiet nebula-testing.service || fail "nebula-testing.service is not active"
    "$SYSTEMCTL_BIN" is-active --quiet k3s.service || "$SYSTEMCTL_BIN" is-active --quiet k3s-agent.service \
      || fail "k3s agent service is not active"
    "$SYSTEMCTL_BIN" is-active --quiet k3s-secret-preflight.service || fail "k3s-secret-preflight.service is not active"

    if check_cluster_ready; then
      echo "qnap-node-join-verify: PASS (node $node_name active locally and Ready in cluster)"
    elif [ "${QNAP_JOIN_REQUIRE_CLUSTER:-0}" = 1 ]; then
      fail "node $node_name is not Ready according to kubectl"
    else
      echo "qnap-node-join-verify: PASS (node $node_name local checks; run --cluster on the testing control plane to assert Ready)"
    fi
    ;;

  --cluster)
    kc=$(detect_kubectl) || fail "no kubectl or k3s kubectl available"
    # shellcheck disable=SC2086
    if ! $kc get node "$node_name" >/dev/null 2>&1; then
      fail "node $node_name is not registered in the cluster"
    fi
    check_cluster_ready || fail "node $node_name is registered but not Ready"
    echo "qnap-node-join-verify: PASS (node $node_name Ready)"
    ;;

  *)
    echo "usage: $0 [--node|--cluster]" >&2
    exit 2
    ;;
esac
