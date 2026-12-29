#!/usr/bin/env bash
# Deterministic operator-context migration gate for P000-P099 before s-agents
# cutover. Runs the hermetic contract suites without touching live routers,
# protected prod-network surfaces or secrets.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

echo "[gate] queue worker/priority pytest"
python3 -m py_compile nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py
python3 scripts/test-priority-bands.py

echo "[gate] deterministic operator-context P000-P099 tests"
python3 agent-queue/incluster-p000-tests.py

echo "[gate] context-scoped parallel lanes"
python3 agent-queue/context-lanes.py --selftest

echo "[gate] context platform / normalized realization / policies / fail-closed"
./scripts/check-k3s-contexts.sh

echo "[gate] etcd/overlay/edge isolation and backups"
./scripts/check-k3s-clusters.sh

echo "[gate] s-gamma SOPS-only target schema"
python3 scripts/check-s-gamma-ssh-target-schema.py --selftest

echo "check-s-agents-migration-gate: PASS (operator-context deterministic suite green; s-agents cutover/fallback remains an operator step)"
