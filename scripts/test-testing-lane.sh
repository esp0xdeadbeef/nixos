#!/usr/bin/env bash
# Hermetic smoke/assertions for the non-prod/testing lane contract.
# Uses only nix eval, nix build and the generated CLI against a fake systemctl.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

eval_instances() {
  nix eval --no-write-lock-file --json \
    ".#nixosConfigurations.$1.config.services.nixosShellVmManager.instances" \
    --apply 'instances: builtins.mapAttrs (_: i: { startOnBoot = i.activation.startOnBoot; serviceConfig = i.runner.serviceConfig or {}; }) instances' \
    2>/dev/null
}

sigma=$(eval_instances s-sigma)
tau=$(eval_instances s-tau)
lane=$(nix eval --no-write-lock-file --json \
  .#nixosConfigurations.s-sigma.config.local.testingLane \
  --apply 'c: { enable = c.enable; exempt = c.alwaysOnTestExemptInstances; nonProd = c.nonProdInstances; low = c.lowPriorityVmName; branch = c.testingBranch; queue = c.testingQueuePath; }' 2>/dev/null)
units=$(nix eval --no-write-lock-file --json \
  .#nixosConfigurations.s-sigma.config.systemd.services \
  --apply 's: { lowWanted = s.s-testing-lowprio-vm.wantedBy; lowConfig = s.s-testing-lowprio-vm.serviceConfig; p0Wanted = s.s-agents-vm.wantedBy; }' 2>/dev/null)

python3 - "$sigma" "$tau" "$lane" "$units" "$repo_root" <<'PY'
import json
import sys
from pathlib import Path

sigma = json.loads(sys.argv[1])
tau = json.loads(sys.argv[2])
lane = json.loads(sys.argv[3])
units = json.loads(sys.argv[4])
root = Path(sys.argv[5])

for name in ("s-k3s-sigma-prod", "s-infra", "s-nebula", "s-agents", "s-router-vpn-egress", "s-gameserver"):
    assert sigma[name]["startOnBoot"] is True, (name, sigma[name])
for name in ("s-k3s-sigma", "s-k3s-sigma-testing", "s-router-clab", "s-router-nixos", "s-router-test-clients", "s-test", "s-testing-lowprio"):
    assert name in sigma, f"s-sigma missing {name}"
    assert sigma[name]["startOnBoot"] is False, f"{name} unexpectedly starts on boot"
# s-tau's k3s guests are excluded from s-sigma's generation closure.
for name in ("s-k3s-tau", "s-k3s-tau-prod", "s-k3s-tau-testing"):
    assert name not in sigma, f"s-sigma unexpectedly carries s-tau guest {name}"
assert sigma["s-testing-lowprio"]["serviceConfig"]["Nice"] == 19
assert sigma["s-testing-lowprio"]["serviceConfig"]["CPUWeight"] == 10
assert sigma["s-testing-lowprio"]["serviceConfig"]["IOWeight"] == 10

for name in ("s-k3s-tau-prod", "s-llm-inference", "s-mail-classifier"):
    assert tau[name]["startOnBoot"] is True, (name, tau[name])
for name in ("s-k3s-tau", "s-k3s-tau-testing", "s-test"):
    assert tau[name]["startOnBoot"] is False, f"s-tau {name} unexpectedly starts on boot"
assert "s-testing-lowprio" not in tau, "low-priority VM must be declared only on s-sigma"

assert lane["enable"] is True
assert set(lane["exempt"]) == {"s-router-neon-new", "s-router-cobalt-new"}
assert all(name in lane["nonProd"] for name in lane["exempt"])
assert lane["low"] == "s-testing-lowprio"
assert lane["branch"] == "testing"
assert lane["queue"] == "agent-queue/testing-queue.json"

assert units["lowWanted"] == [], "low-priority VM must not be started on boot"
assert units["lowConfig"]["Nice"] == 19
assert units["lowConfig"]["CPUWeight"] == 10
assert units["lowConfig"]["IOWeight"] == 10
assert units["lowConfig"]["MemoryHigh"] == "4G"
assert "multi-user.target" in units["p0Wanted"], "P0 worker should remain always-on"

queue = json.loads((root / "agent-queue/testing-queue.json").read_text())
assert queue["tasks"], "testing queue is empty"
ids = set()
for task in queue["tasks"]:
    assert task["id"] not in ids
    ids.add(task["id"])
    prio = task["priority"]
    assert prio.startswith("P") and 200 <= int(prio[1:]) <= 999, f"{task['id']} is not P200-P999: {prio}"
    assert task["branch"] == "testing", f"{task['id']} not routed to testing"
    assert task.get("acceptance") and task.get("acceptance_checks")
print(f"testing-lane config assertions passed ({len(ids)} P200-P999 issue entries)")
PY

cli=$(nix build --no-link --print-out-paths --no-write-lock-file --impure \
  --expr '(builtins.getFlake (toString ./.)).nixosConfigurations.s-sigma.config.local.testingLane.cli' \
  2>/dev/null)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/systemctl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$SYSTEMCTL_LOG"
if [ "$1" = "is-active" ]; then echo inactive; fi
SH
chmod +x "$tmp/systemctl"
export SYSTEMCTL_BIN="$tmp/systemctl"
export SYSTEMCTL_LOG="$tmp/systemctl.log"

"$cli/bin/testing-lane" start s-test s-testing-lowprio
"$cli/bin/testing-lane" stop s-test s-testing-lowprio
"$cli/bin/testing-lane" start s-router-neon-new s-router-cobalt-new
"$cli/bin/testing-lane" status s-test >/dev/null
if "$cli/bin/testing-lane" start s-agents 2>/dev/null; then
  echo "FAIL: testing-lane allowed starting the P0 worker" >&2; exit 1
fi
if "$cli/bin/testing-lane" start s-k3s-sigma-prod 2>/dev/null; then
  echo "FAIL: testing-lane allowed starting a prod workload" >&2; exit 1
fi

grep -Fx 'start s-testing-lowprio-vm.service' "$SYSTEMCTL_LOG" >/dev/null
grep -Fx 'stop s-testing-lowprio-vm.service' "$SYSTEMCTL_LOG" >/dev/null
grep -Fx 'start s-test-vm.service' "$SYSTEMCTL_LOG" >/dev/null
grep -Fx 'stop s-test-vm.service' "$SYSTEMCTL_LOG" >/dev/null
if grep -Eq '(^| )(s-agents|s-router-neon-prod)-vm\.service$' "$SYSTEMCTL_LOG"; then
  echo "FAIL: low-priority CLI touched prod/P0 unit" >&2; exit 1
fi
echo "testing-lane on-demand smoke passed"
