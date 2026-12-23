set -euo pipefail

# Automatically roll out an admitted host-generation image for a running k3s
# nixos-shell VM. The manager's own transaction handles stop, functional
# health check, promotion and rollback; this script only supplies the
# authorized rollout trigger when a host auto-upgrade has admitted a new image.
for vm in "$@"; do
  unit="${vm}-vm.service"
  systemctl is-active --quiet "$unit" || continue

  status=$(vm-status "$vm")
  phase=$(jq -r '.phase // empty' <<<"$status")
  [ "$phase" = "running" ] || continue
  stopped=$(jq -r '.authority.explicitlyStopped // false' <<<"$status")
  [ "$stopped" = "false" ] || continue
  source_kind=$(jq -r '.candidate.sourceKind // empty' <<<"$status")
  [ "$source_kind" = "host-generation" ] || continue

  candidate=$(jq -r '.candidate.image // empty' <<<"$status")
  current=$(jq -r '.current.image // empty' <<<"$status")
  [ -n "$candidate" ] || continue
  [ "$candidate" != "$current" ] || continue

  echo "k3s-vm-auto-rollout: rolling out ${vm} candidate ${candidate}"
  vm-rollout "$vm"

  # vm-rollout requests the supervisor switch and returns; wait until the
  # candidate is promoted or quarantined so a later timer tick does not signal
  # a rollout that is still in progress.
  deadline=$((SECONDS + 900))
  while [ "$SECONDS" -lt "$deadline" ]; do
    sleep 5
    status=$(vm-status "$vm")
    pending=$(jq -r '.candidate.image // empty' <<<"$status")
    [ "$pending" = "$candidate" ] || break
  done
done
