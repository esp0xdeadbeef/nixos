# s-agents agent-runner / local-k3s migration: status and blocker record

Sanitized. No secret values, private URLs, public addresses or protected
prod-network paths are included.

## What is committed and verified (not blocked)

`183d84a` wires the pinned `agent-runner` flake input on `s-agents`:

- `flake.nix` pins `esp0xdeadbeef/agent-runner` at
  `43f4f2c5770a93905ac3eff182107ae6f1ab42b6` (`git+ssh`, private repo,
  `nixpkgs` follows the root input); `flake.lock` adds only that node.
- `nixos/virtual-machine/nixos-shell-vm/s-agents/default.nix` imports
  `inputs.agent-runner.nixosModules.default` and enables
  `services.agent-runner` with `stateDir = /persist/agent-queue`, the Pxxx
  queue kept in nixos (`esp0xdeadbeef/nixos`,
  `agent-queue/queue.json`, `main`, `deepseek-flash`) and
  `localK3s = { enable = true; dataDir = "/persist/k3s"; }`.
- `systemd.services.agent-queue.enable = false`: the legacy queue worker stays
  declared for rollback but is disabled so only the new service can be the
  single active worker. The status-report check now asserts `agent-runner`.
- `ci/prod-pins.lock` refreshed because it records a hash of `flake.nix`.
- `scripts/check-s-agents-agent-runner-wiring.sh` asserts the wiring by eval.

Verification (run on s-agents, 2027-01-02):

```
$ scripts/check-s-agents-agent-runner-wiring.sh
check-s-agents-agent-runner-wiring: PASS (rev 43f4f2c5770a93905ac3eff182107ae6f1ab42b6)

$ nix eval .#nixosConfigurations.s-agents.config ...
{"arDataDir":"/persist/k3s","arEnable":true,"arLocalK3s":true,
 "k3sDataFlag":true,"k3sEnable":true,"k3sRole":"server",
 "legacyQueueEnable":false}

$ nix eval .#nixosConfigurations.s-agents.config.system.build.toplevel.drvPath
/nix/store/rghqd48ygkm1synj6yn0lxi31in5dbd5-nixos-system-s-agents-26.11.20261231.32495c7.drv

$ nixpkgs-fmt --check flake.nix s-agents/default.nix   -> 0 reformatted
$ nix-instantiate --parse flake.nix / default.nix       -> ok
$ scripts/check-prod-pins.sh                            -> protected production pins unchanged
$ scripts/check-flake-lock-paths.sh                     -> rc 0
$ scripts/check-s-agents-migration-gate.sh              -> PASS
```

`agent-runner` at the pinned rev: `nix flake check --no-build` -> all checks
passed; `tests/repo-hygiene.sh` -> PASS; no hostPath/privileged manifests
(`k8s/base/namespace.yaml` = Namespace + ResourceQuota + LimitRange with
restricted PSA).

State was inventoried and `state.json` backed up outside git under
`/persist/agent-queue/backup-20270102T134017Z` (`manifest.json` names/sizes
only; jobs=435 top entries, sessions=568, goals=0; no state/jobs/sessions/
goals/prompts/secrets in the repo).

## Verified hermetically (not the live cutover)

- Rootless k3s server (`--disable-agent`) runs as the unprivileged user and
  reaches API readiness (`/readyz` -> `ok`).
- `scripts/install.sh --dry-run` and two `apply` runs against that server:
  namespace/agent-runner created, `resourcequota/agent-runner-quota` and
  `limitrange/agent-runner-limits` created, second apply all `unchanged`,
  namespace labels carry `pod-security.kubernetes.io/enforce=restricted`, no
  pods (hence no hostPath/privileged pod).
- One P200/testing task executed end-to-end through OpenCode v2.7.0
  (`opencode run --standalone --auto --format json --model
  deepseek/deepseek-flash --archived`) on a local `testing` branch repo: the
  model wrote the requested `P200_NOTES.md` (`agent-runner P200 end-to-end OK`)
  and replied `DONE`; `result.json` recorded `status: success`; the change was
  reverted (rollback) and the repo returned clean.

## World blocker: live cutover cannot run from inside s-agents

The live acceptance steps (k3s Ready on `/persist/k3s`, the live single active
queue worker with the legacy worker paused/drained, and the tested
cutover/rollback) need the operator hypervisor path (`vm-rollout s-agents`
after the coordinator push), not this guest.

```
$ sudo -n true
sudo: /run/current-system/sw/bin/sudo must be owned by uid 0 and have the setuid bit set
rc=1

$ systemctl is-active k3s
inactive
rc=4

$ unshare -Urn bash -c 'k3s server --rootless --data-dir /tmp/k3s-probe2'
level=fatal msg="expected sysctl value \"net.ipv4.ip_forward\" to be \"1\", got \"0\""

$ systemctl show -p MainPID --value agent-queue
1991

$ mkdir -p /persist/k3s
mkdir: cannot create directory '/persist/k3s': Permission denied
```

The guest has no root (`sudo` setuid missing, `/persist` root-owned), rootless
k3s needs the host `net.ipv4.ip_forward=1` sysctl it cannot set, and the legacy
`agent-queue` worker that must be paused/drained is the very process executing
this task (PID 1991). The supported cutover is the operator's `vm-rollout
s-agents` on the hypervisor after the coordinator's single push; this segment
is forbidden to push.
