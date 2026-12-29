# P0 worker and break-glass box (currently `s-agents`)

`s-agents` is the single P0 autonomous worker and the fleet break-glass box.
The hostname is historical: the box's current role is closer to
"break-glass/P0" than to a general agent workbench. A future rename (such as
`s-breakglass` or `s-p0`) is tracked at the bottom of this document;
until then all paths, hostnames, SOPS files and service names keep the
`s-agents` spelling.

## Role and placement

- Runs as a `nixos-shell` VM on `s-sigma` at Nebula mesh address
  `100.64.0.19`; persisted state lives under `/persist` on the hypervisor's
  `s-agents` VM persist directory.
- Runs the concurrent privileged `P000`-`P199` queue-grabber worker (`agent-queue.service`), the Pi
  agent chat and helpers, router-bot services, and the repo/secret watchers.
- Has declarative SSH access to the fleet as a break-glass host: the
  `s-agents` identity in `ssh-keys/manifest.json` is trusted on the machines
  that import the shared SSH authorization profile or list it explicitly.
  This is declared in Nix, never by hand-editing `authorized_keys`.
- Break-glass SSH access does not bypass repository policy: the protected
  production paths (`prod-network/prod/`, `prod-network/current/`, protected
  prod router configs/secrets) still require explicit operator approval.

## Declarative access model

- Identity: `s-agents` in `ssh-keys/manifest.json`
  (`ssh-keys/deadbeef/s-agents/`). Keys are rotated through `scripts/rekey`;
  consumer hosts read the manifest via `library/ssh-keys.nix`.
- Shared profile `profiles/nixos/ssh/deadbeef-authorized-keys.nix`
  intentionally does **not** include `s-agents`: it is imported indirectly by
  protected prod router shapes through `nixos-shell-host.common`. Do not add
  `s-agents` or other experimental keys there.
- Non-protected hosts get the break-glass grant from the explicit
  `profiles/nixos/ssh/s-agents-authorized-keys.nix` profile: `s-sigma`,
  `s-tau`, `s-ap-nighthawk` and `s-nebula-cobalt` import it
  directly; the remaining hosts use the explicit host lists below. `nixos-shell`
  host-config router shapes already declare their own `s-agents` key set and
  are not changed by this profile.
- Explicit host authorizations:
  - `nixos/laptop/l-esp/default.nix` (`deadbeef` and `root`)
  - `nixos/laptop/l-envil/default.nix`
  - `nixos/laptop/l-portal/default.nix`,
    `nixos/laptop/l-portal-unstable/default.nix`
  - `nixos/server/s-gamma/ssh.nix`, `nixos/server/s-delta/ssh.nix`
    (`deadbeef` and `root`)
  - `nixos/server/s-nodus/default.nix`,
    `nixos/server/s-nodus-nixos-hardware/default.nix`
  - `nixos/virtual-machine/nixos-shell-vm/s-test-l-esp/default.nix`
  - `nixos/virtual-machine/dedicated-vm/l-envil-llm-jail/default.nix`
- On hosts with `sudo-nopasswd`, logging in as `deadbeef` is root-equivalent.
  On hosts where root SSH is enabled, `s-agents` is also in the root key list.
  `s-agents` itself keeps `PermitRootLogin = "no"` and empty root
  authorized keys; operators and the break-glass identity log in as
  `deadbeef` and use passwordless sudo inside the VM.
- All host changes are declarative Nix: do not add keys manually to
  `authorized_keys` files or `/persist` on a live host.

## SOPS and identity

- `s-agents` root age identity is
  `/persist/root/.ssh/id_ed25519` (corresponding to the `s-agents-r` anchors
  in `.sops.yaml`); the user identity is `/home/deadbeef/.ssh/id_ed25519`
  (`s-agents-u` anchors). Keep both current in `.sops.yaml` and update
  affected files with `sops updatekeys -y <file>`.
- Host secrets use `secrets/s-agents.yaml` as the default SOPS file; the
  per-box DeepSeek key is `secrets/deepseek-s-agents.yaml`; the internal Git
  endpoint/PSK is `secrets/agent-git.yaml` (restricted to the s-agents
  recipients, rotated with `scripts/rekey agent-git rotate`). While the
  endpoint is empty the worker falls back to GitHub with the `gh-token` secret;
  transient endpoint errors are retried and never self-pause the queue.
- Secret-access guard and alerting are documented in
  `docs/agent-watchers.md`; the operator mail credentials come from the
  existing SOPS mail account/mailbox entries and are materialized only as
  `/run/secrets/agent-git-*`/mail env files. Never print decrypted values or
  embed private URLs/credentials in repo files, tests, logs or audit output.
- Key rotation: follow `docs/rekey.md`. The `s-agents` identity has
  `githubAccount` metadata, so `scripts/rekey ssh stage` adds the pending key
  to GitHub and `prune` removes the previous key after the grace period.

## Services and control paths

- `agent-queue.service`: concurrent P0 queue-grabber worker (adaptive off→low→high→max ladder, retries at off first, no deepseek-v4-pro). State is under
  `/persist/agent-queue/` (`state.json`, `jobs/`, `sessions/`, `current.pid`,
  `PAUSE`); operator controls are `agentctl status|pause|resume|kill`.
  The queue file is `agent-queue/queue.json`; queue tasks are consumed when a
  grabber worker pops them and completed via adaptive segment goals plus
  post-check/validation and verified push.
- `agent-chat` + `agent-chrome`: persistent Pi tmux chat and headless
  Chromium debugging endpoint on loopback.
- `repo-watch.timer`: periodic fetch/sync of the owner's repositories into
  `/persist/home/deadbeef/github`; dirty/diverged worktrees are preserved.
- Router-bot services/timers (`router-*`) and the P0/secret watchers; see
  `agent-queue/README.md` and `docs/agent-watchers.md`.
- Runtime logs: `sudo journalctl -u agent-queue -u repo-watch -u router-loop`
  on the VM; per-job logs under `/persist/agent-queue/jobs/<id>/worker.log`.

## Break-glass procedures

1. Normal operator access: `ssh deadbeef@100.64.0.19` from an operator host
   with a trusted key, then `sudo -i` if needed. The root account itself has
   no authorized keys.
2. Inspect/control the worker: `agentctl status`, `agentctl pause`,
   `agentctl resume`, `agentctl kill`; inspect
   `/persist/agent-queue/state.json` and the latest job/session files.
3. Update/deploy the VM: first update the hypervisor checkout to the intended
   main revision and pause/drain the queue. On the hypervisor `s-sigma`
   (deadbeef has passwordless sudo), activate the host generation so the
   manager admits the new `s-agents` image as a candidate, then run
   `sudo vm-rollout s-agents` and `sudo vm-status s-agents`; `vm-rollout` is
   preferred (it rolls out the already-admitted host-generation candidate
   without a local-flake `vm-update` build). If `s-sigma` is unavailable, use
   the `s-tau` bare-metal fallback after verifying its repo/closure. Never run
   `nixos-rebuild switch`/`boot` inside `s-agents` or any nixos-shell VM.
   `vm-update` and `vm-rollout` both call `authorize_start`, which clears the
   explicit-stop marker; if the VM must end stopped, issue/queue
   `systemctl stop <vm>-vm.service` after the action is authorized (a stop
   during rollout revokes the rollout and leaves the candidate pending), not
   before the manager command. `s-agents` may invoke `vm-rollout` itself only
   after the hypervisor's declarative s-agents SSH grant is deployed and the
   boot/decryption/fallback gate below has passed.
4. If the VM will not boot or the worker is wedged: use the hypervisor's
   `vm-status`/`vm-rollout`/`vm-attach` controls to fall back to the previous
   image or inspect the guest, then repair from the repo; keep `/persist`
   intact and never discard the queue/session/job state.
5. If the hypervisor or mesh is unavailable: use the operator laptop/portal
   paths to reach the remaining hosts; the break-glass box is intentionally
   single-host today, so protect its `/persist` and SOPS identity like any
   other operator credential.

## Change-safety gate: protected routers, boot, Nix-store decryption and bare-metal fallback

Auth, SOPS-identity and shared-profile changes can alter protected prod
routers even when no protected file was edited (such as through
`nixos-shell-host.common`, `library/10-vms/.../host-config*`, `ssh-auth.nix`
or `library/ssh-keys.nix`). Treat those as protected-surface changes:

1. **Isolate the change first.** Keep break-glass grants in
   `s-agents-authorized-keys.nix` or explicit non-protected host modules;
   never widen a shared profile consumed by prod routers. If a protected
   router genuinely must change, obtain explicit operator approval naming the
   exact protected files before touching it.
2. **Build and inspect on a canary.** Build the host closure
   (`nix build .#nixosConfigurations.<host>.config.system.build.toplevel`)
   and render the changed SSH/SOPS settings. Do not `switch` yet. Choose a
   bare-metal server whose `eno1` carrier/router is inactive and that has no
   active router config: currently `s-tau` (verify `ip -br link show eno1` is
   `DOWN`/`NO-CARRIER` and the router VM/carrier unit is not active before
   using it). Never run the canary boot on `s-sigma` while its `eno1` router is
   active, and never on a protected prod router.
3. **Boot test with a staged stop service.** Apply the candidate with
   `nixos-rebuild boot` (so the test unit is already part of the staged boot
   generation, not injected imperatively), then reboot into it. The temporary
   `p0-boot-secret-check.service` runs after sops-nix secret materialization,
   verifies that the required secrets decrypt and materialize from the Nix
   store closure, persists evidence to `/persist/p0-boot-check/`, and then
   stops/powers off the host (or stops the candidate before it can serve
   traffic) so the test generation cannot cause a DoS or forward traffic.
   Check the persisted evidence, remove the temporary stop service, and roll
   back/continue with the normal boot; verify boot success, SSH login with
   every expected key, no lockout, `systemctl is-system-running`, failed units,
   and rollback entry availability.
4. **Verify decryption from the Nix store.** After the boot, check the sops-nix
   activation/manifest for the built closure: every expected secret must be
   decrypted and materialized under `/run/secrets` (or the user secret path)
   from the encrypted store sources using the host's persisted age identity.
   Check the sops-nix unit/journal for failures and do not substitute manual
   secret copies. If any secret fails, roll back before touching other hosts.
5. **Verify independent bare-metal fallback.** Repeat the build/boot/decrypt/
   SSH check from a separate real bare-metal machine that does not depend on
   `s-sigma` or `s-agents` (such as `s-tau`, with operator laptops as the
   independent control path). Confirm operator keys (`l-esp`, `l-portal`,
   `l-envil`) and any required SOPS recipients can still build, decrypt and
   access the fleet if `s-sigma` or `s-agents` is down. A change may not make
   `s-sigma` or `s-agents` the sole recovery path.
6. **Only then switch.** Keep the previous system generation and old key
   generation during grace; deploy the remaining hosts one at a time, record
   the commands/generations/evidence (without secret values or private URLs),
   and roll back on any failure. Never prune old keys or remove the old boot
   entry until every host and the bare-metal fallback have passed.

## Main-branch protection and priority classes

This protection contract is documented as a P0 change
(`p0-document-main-protection`); P0 push-first remains the exception.

Exact rule:

- Only `P000`-`P099` (prod/urgent/direct fix; main push allowed, serialized queue-grabber worker,
  direct main push-first) may push directly to `main`, and only through
  the trusted `s-agents` break-glass worker/operator path. `P000`-`P099`
  issues/fixes still push directly to `main` immediately (push-first), after the
  max post-check and pre-prod validation gates pass.
- `P100`-`P199` (pre-prod urgent but no fire) must never push directly to
  `main` or `testing`: it routes only to a preprod/task branch (default
  `preprod/<task-id>`) and a reviewed PR; on creation/activation the worker
  notifies the `P000`-`P099` queue/operator.
- `P200`-`P999` (testing/wishlist; must be implemented someday, nice-to-have)
  must never push directly to `main`: it routes only to the `testing` branch
  and `agent-queue/testing-queue.json` (plus low-priority VM
  `s-testing-lowprio`); on creation/update the worker notifies the related
  `P100`-`P199` task/operator. When a `P100`-`P199` change is included in a
  `P000`-`P099`/main merge, the worker notifies the operator/requester who made
  the original future request.
- The queue worker enforces this fail-closed: missing/empty/malformed priority
  is rejected; `P100`-`P999` with target `main`/`refs/heads/main` is rejected
  before pi launch and before any queue or goal push; `P100`-`P199` routes only
  to its preprod/task branch; `P200`-`P999` routes only to `testing`;
  `push_branch` enforces the same band rule.
- The priority rule lives in the worker because branch protection only knows
  the pushing identity, not the task priority. Both layers are required.

Priority/worker classes:

- `P000`-`P199` tasks are executed only by the `s-agents` break-glass worker;
  only `P000`-`P099` has the trusted-worker direct-main exception.
  `P100`-`P199` uses a preprod/task branch and PR; `P200`-`P999` uses the
  testing push street (`testing` branch, `agent-queue/testing-queue.json`) and
  never pushes to `main`. Agents first check the testing branch/queue and the
  dedicated low-priority testing VM `s-testing-lowprio` for an existing fix
  before duplicate work; see `docs/nonprod-testing-lane.md`.
- Other VMs/agents receive only scoped per-repo/per-environment tokens,
  read-only mirrors, or separate testing/preprod deploy credentials. They never
  receive `s-agents` break-glass access or main-push authority; testing/preprod
  credentials stay separate from production.

Migration/configuration notes:

- *Internal Git / Forgejo (canonical)*: add a protected-branch rule for `main`
  (branch protection/ruleset): enable protection, block force-push and
  deletion, require PR/review/status checks, and whitelist only the dedicated
  `s-agents` trusted-worker/main-push identity for direct pushes. Keep an
  explicit operator emergency recovery path. Configure via the forge UI/API
  using runtime SOPS admin material, never committed URLs or credentials. Stage
  by proving `P000`-`P099` direct-main still works, `P100`-`P999` direct-main is rejected/routed
  to its task branch, and reviewed PR merge works before enforcing.
- *GitHub*: apply equivalent `main` branch protection/ruleset: restrict direct
  pushes to the trusted maintainer/break-glass identity (or disallow all direct
  pushes if GitHub is a one-way mirror), require PRs/reviews/status checks,
  block force-push/delete, and remove write/deploy keys from other VMs. Keep
  Actions/secrets/webhooks disabled on mirrors; canonical protection decisions
  remain on the internal forge. Run the same verification before enforcement.
- Rollback/recovery: keep the previous protection configuration and operator
  emergency path documented; if actor-restricted direct push is unavailable,
  deny direct pushes for normal users/tokens and allow only reviewed PRs or the
  dedicated `s-agents` identity. No private URLs or credentials in docs, tests,
  logs or audit records.

## Guardrails and non-goals

- The break-glass worker is good-faith automation, not a security boundary
  between operator and bot; full host access is deliberate for break-glass
  work.
- Push-first direct-main applies only to `P000`-`P099` tasks (trusted-worker
  exception); `P100`-`P199` routes to preprod/task branches and PRs, and
  `P200`-`P999` routes to the testing branch/testing queue. All
  workers must still respect protected-path approval, SOPS
  encryption/recipient checks and the pre-push privacy scan.
- Do not use the break-glass access to perform SAT or to add other agent
  hosts to authorizations; SAT remains an explicit operator step.

## Rename checklist (future)

Renaming `s-agents` to `s-breakglass`/`s-p0` is a cross-cutting migration and
is intentionally not done in this document change. It touches:
- VM inventory `nixos/server/nixos-shell-vm-inventory.nix` and the
  `nixosConfigurations`/`nixos-shell-servers` host name;
- persist state and VM manager cache directories on `s-sigma`
  (`/persist/vm-persists/s-agents`, manager records);
- `secrets/s-agents.yaml`, `secrets/deepseek-s-agents.yaml` and any
  `.sops.yaml` path rules/anchors (`s-agents-u`, `s-agents-r`);
- `ssh-keys/deadbeef/s-agents/` + `ssh-keys/manifest.json` identity name and
  all `trustedKeysFor`/`trustedKeysForAll "s-agents"` consumers;
- `agent-queue`/service names (`s-agents-repo-watch`), docs, and the
  `esp0xdeadbeef/s-agents` references;
- GitHub/deploy identities before rotating the old key out.
Do the rename in one staged change: add the new identity/name as an alias,
deploy every consumer, switch the VM state and paths, verify SSH/SOPS/builds,
then remove the old name.

## Blocked deployment probes (agent-queue rollout)

The `s-agents` queue worker image cannot be rolled out from inside this VM:
`command -v vm-rollout` and `command -v vm-update` both exit 1 here, and this
VM runs neither `nixos-shell-vm-manager` nor `nixos-rebuild` (forbidden inside
`s-agents`). The live unit still executes the pre-existing store path
`/nix/store/d5fw2s6x4l7s16p8fl9ndv7l36r3z4bb-agent-queue.py` (system
`/nix/store/j5vhqam24b8mpn3ax8c6ps22h48z7k4d-nixos-system-s-agents-26.11.20261228.c0e0185`).
Rollout requires the hypervisor `s-sigma` to admit the new candidate and run
`sudo vm-rollout s-agents`; no in-VM workaround exists.
