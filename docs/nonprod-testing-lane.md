# Non-prod/testing lane and testing push street

This document records the single declarative policy for non-prod/test workloads
and the P2+ testing branch routing. It is operational documentation; the live
configuration is `profiles/nixos/testing-lane.nix` (`local.testingLane`) and
`nixos/server/nixos-shell-vm-inventory.nix`.

## 1. Workload policy (single profile/option)

Every host that imports the nixos-shell VM inventory gets
`profiles.nixos.testing-lane` (exported as `profiles.nixos.testing-lane`) and
the `local.testingLane` option:

- `enable` (default `false`) declares the dedicated low-priority testing VM on
  that hypervisor. Only `s-sigma` sets it true.
- `nonProdInstances` is the one classification list for preprod/testing and
  legacy lab helpers: `s-k3s-sigma`, `s-k3s-tau`,
  `s-k3s-sigma-testing`, `s-k3s-tau-testing`, `s-router-clab`,
  `s-router-nixos`, `s-router-test-clients`, `s-test`, `s-test-l-esp`, plus the
  two SAT candidate names below.
- `alwaysOnTestExemptInstances` is exactly
  `[ "s-router-neon-new" "s-router-cobalt-new" ]`. These are the only
  test/SAT VMs exempt from the non-prod boot filter. They are not added to
  `startOnBootInstances`; the production router candidate safety rule
  ("never auto-starts") stays intact. If an operator explicitly puts one of
  them in `startOnBootInstances`, the policy permits it.
- `startOnBootAllowed` in the inventory is the single gate. The inventory
  assertion rejects any non-prod name in `startOnBootInstances` unless it is in
  the exemption list. The `-new` names are therefore the only always-on
  test/SAT exception; everything else is off the boot path by default on
  `s-sigma`/`s-tau` and everywhere else the inventory is used.
- `lowPriorityVmName` defaults to `s-testing-lowprio`; the inventory only
  declares that instance when `local.testingLane.enable` is true.

Prod/required workloads stay on boot on `s-sigma`:
`s-k3s-sigma-prod`, `s-infra`, `s-nebula`, `s-agents`, `s-router-vpn-egress`,
`s-gameserver`. On `s-tau`: `s-k3s-tau-prod`, `s-llm-inference`,
`s-mail-classifier`. Non-prod/test VMs are not started at boot and are never
built into a special "test mode" branch of the hypervisor configuration.

### On-demand start/stop

`local.testingLane.cli` installs `testing-lane` on the hypervisors. It wraps
the existing `nixos-shell-vm-manager` units; it does not define a second VM
lifecycle or CI system:

```sh
testing-lane start s-k3s-sigma-testing s-test
testing-lane status
testing-lane stop s-k3s-sigma-testing s-test
```

The wrapper refuses anything not in `nonProdInstances` (including prod
instances and the serial P0 worker `s-agents`). `SYSTEMCTL_BIN` can be
overridden only for hermetic smoke tests; production uses systemd's
`systemctl` on `<vm>-vm.service`.

### Dedicated low-priority VM

`s-testing-lowprio` is declared on `s-sigma` only by `local.testingLane.enable`
and has a normal `s-testing-lowprio-vm.service` managed by the existing VM
manager. It is deliberately:

- `activation.startOnBoot = false`, `restartOnGuestShutdown = false`,
  `rolloutCandidateOnGuestShutdown = false`,
  `useCandidateOnExplicitStart = false` (no automatic rollout/restart);
- `runner.serviceConfig = { Nice = 19; CPUWeight = 10; IOWeight = 10;
  MemoryHigh = "4G"; OOMScoreAdjust = 1000; }` so CPU/IO pressure from it does
  not starve prod or the P0 worker;
- user-mode QEMU networking and no per-host SOPS secrets, so it cannot attach
  to prod bridges or read prod secrets;
- separate from `s-agents-vm.service` (the serial P0 worker) and from every
  prod VM unit. Starting/stopping `s-testing-lowprio-vm.service` never touches
  `s-agents-vm.service` or `s-router-neon-prod-vm.service`; there is no
  `Conflicts=`/`Wants=` edge to them.

### vm-manager follow-up (defined interface, not hardcoded around)

The existing manager already supports `activation.startOnBoot = false` and
per-instance `runner.serviceConfig`, which is all this lane needs to keep
non-prod VMs off boot and low-priority at runtime. A host generation still
builds every enabled image through `system.extraDependencies` and
`maxConcurrentBuilds = 1` has no priority classes. The required cross-repo
interface for `nixos-shell-vm-manager` is:

- per-instance `activation.priority` (`"low" | "normal" | "critical"`, default
  `"normal"`) that orders the bounded build-token pool so a low-priority
  testing build never delays a prod/P0 candidate;
- optional lazy/on-demand image admission for instances with
  `activation.startOnBoot = false` so test-only images do not inflate every
  prod host generation closure.

Until that lands, the lane uses only the manager's existing supported options
above (no patched manager, no alternate lifecycle wrapper), and the follow-up
is recorded here for the manager repository.

## 2. Testing push street and queue routing

- **P0xx (`P000`-`P099`)**: direct push to `main`, push-first, through the trusted
  `s-agents` worker/operator path.
- **P1xx (`P100`-`P199`)**: pre-prod urgent; must use an explicit non-main task branch and
  reviewed PR/merge path. Missing/empty/malformed priority or a main target is
  rejected fail-closed in the worker before pi launches or any push.
- **P2xx (`P200`-`P299`)**: carried in `agent-queue/testing-queue.json` on the `testing` branch
  (the main-branch copy is the issue snapshot for this migration). The worker
  reads the main queue plus the testing branch queue; a P2xx task with no
  `branch` is automatically routed to `testing`, never `main`. An explicit
  `branch: main` is rejected fail-closed by both validation and
  `push_branch`. Consuming a P2xx task removes its entry from the testing branch
  queue and pushes only to the testing branch; `main` is untouched. A missing
  testing branch is created locally from `main` for the first P2xx task.
- **P0/P1 duplicate check**: every goal document generated by the worker
  instructs P0/P1 agents to check the `testing` branch and
  `agent-queue/testing-queue.json`, plus the `s-testing-lowprio` VM, for an
  existing fix or in-progress change before starting duplicate work. Prod-
  critical P0/P1 fixes still push directly to main when no existing fix covers
  them.
- **Improvement conversion**: actionable items from `improvement.md` are
  recorded as P2/P3 entries in `agent-queue/testing-queue.json`, each with
  `acceptance` and machine-checkable `acceptance_checks`. They are not P0
  backlog entries and are never pushed to `main` directly.
- **Orchestration**: reuse existing tooling only — `nix flake check --no-build`
  and targeted `nix eval` for config contracts, `nix-eval-jobs`/Hydra
  jobset evaluation where a cluster job is wanted, and the existing
  `nixos-shell-vm-manager` service/operator commands (`vm-status`,
  `vm-rollout`, `vm-update`, unit tests) for VM lifecycle. No new CI service or
  custom scheduler was added.

## 3. Decisions and evidence

- Protected paths (`prod-network/prod/`, `prod-network/current/`,
  `prod-network/testing/` and prod secrets) were not edited; the testing branch
  queue references only repo/source paths.
- Validation commands and outputs are recorded in the P0 goal job evidence and
  reproduced by `scripts/test-testing-lane.sh` (Nix eval + hermetic CLI smoke)
  and the existing worker selftests (`agent-queue.py --selftest`,
  `cleanup-verifier.py --selftest`).

### Observed validation (local/hermetic; no live deploy)

- `scripts/test-testing-lane.sh` — `testing-lane config assertions passed
  (6 P2+ issue entries)` and `testing-lane on-demand smoke passed`: proves
  `s-sigma`/`s-tau` start-on-boot sets, exemption list containing
  `s-router-neon-new` and `s-router-cobalt-new`, the low-priority unit's
  `wantedBy = []` / Nice 19 / CPU/IO weights, and that the CLI starts/stops
  `s-testing-lowprio-vm.service` while refusing `s-agents` and
  `s-k3s-sigma-prod`.
- `python3 nixos/virtual-machine/nixos-shell-vm/s-agents/agent-queue.py
  --selftest` — passes; covers P0/P000 direct-main allow, P1/P2+ direct-main
  rejection before pi launch, P1 task-branch routing, P2+ default `testing`
  branch routing with queue consumption on testing and `main` untouched, and
  the P0/P1 testing-branch/VM duplicate-check prompt.
- `python3 nixos/virtual-machine/nixos-shell-vm/s-agents/cleanup-verifier.py
  --selftest` — pass-path fixture reports 9 checks PASS; the intentionally
  broken fixture still triggers exactly one redacted alert.
- Targeted Nix evals of `s-sigma`/`s-tau` `services.nixosShellVmManager.instances`
  and `s-sigma` `local.testingLane` / `systemd.services` confirm the values
  above; `s-testing-lowprio` evaluates to a NixOS VM closure.
- Full `nix flake check --no-build` is slow on this tree because unrelated
  router/nodus configurations are multi-GiB to instantiate; no failure was
  observed in the configurations checked before timeout, and the lane-specific
  eval/smoke checks above are the focused gate.
