# NixConfig Conventions for LLMs

A friendly guide to how we work in this repo. The rules are firm, but the tone
doesn't have to be — thanks for reading them.

In all cases keep `flake.nix` as small as possible, and put new
host-specific things in the host's `default.nix` (home-manager / nixos
directories). Think of `flake.nix` as wiring only.

Please don't use worktrees or similar — just commit and push straight to
`main`. If you need to include someone else's pending work to make the push
clean, that's fine too.

## Never scan `/nix/store`

Please avoid `find /nix/store`, recursive `grep`/`rg` over `/nix/store`, or any
store-wide walk. It is huge, slow and rarely gives a useful answer. Resolve the
exact path with Nix instead: `nix eval`, `nix flake metadata`, `nix build
--print-out-paths`, `nix path-info`, `nix why-depends`, or inspect only the
specific known store path you already resolved. Reaching for `nix <something>`
first is the default; crawling the store is almost never the answer.

## Approach

We prefer the **best + safest** solution over the simplest + fastest. This
config is headed for production, so a little extra care pays off: if doing it
right takes longer, that time is worth it. In particular:

- Fix the root cause rather than layering a workaround over a broken mechanism.
- When replacing a design, migrate it fully (including its FS contract items
  and tests) instead of leaving a legacy or dual mechanism behind "for
  back-compat".
- Keep the repo tidy: no stale branches, no reformatting noise mixed into a
  semantic change, no half-finished migrations.
- A complete fix that lands a little later is better than a shortcut that
  ships today and needs revisiting in prod.

## Network layer discipline (network-* repos and this repo's network work)

The FS contract is the contract. "It renders / it works" is not evidence
you placed a behavior in the right layer.

- The single canonical specification is `~/github/network-codex-agent/GAMP/FS/README.md`;
  site behavior is in `~/github/network-site-esp/GAMP/FS/README.md`. Before
  touching any network code or network config, read the applicable URS and FS
  README files themselves, not a summary. Cite stable `FS-NNN` IDs and
  owning-layer facts only. Legacy multi-layer spec documents, trace-chain IDs
  and generated status tables are retired and must not be reintroduced.
- State in your plan which spec sentence assigns the behavior to the layer
  you are about to edit (compiler / forwarding-model / control-plane-model /
  realization-model / renderer).
- Verify the layer's real input contract from the code entry points (what it
  consumes and emits), not from the docs alone. Docs that contradict the code
  are a finding, not a license to follow the code.
- If the URS/FS does not state the responsibility, or states it incorrectly:
  ADD OR FIX THE REQUIREMENT in `~/github/network-codex-agent/GAMP/FS/README.md`
  (or site `network-site-esp/GAMP/FS/README.md`); URS stays untouched
  FIRST, in the same change, with the descriptive-category sentence — then
  implement against it. Do not invent layer behavior the spec does not assign,
  and do not "just make it work" in the wrong layer because the spec is silent.
- Network meaning (routes, routing style, loopbacks, NAT/NAT66, DNS policy,
  firewall allows, prefixes) computed in a layer the spec assigns to another
  layer is a bug. Cite the authorizing FS/URS sentence in the commit message.
- The intent/realization split is non-negotiable: routing style and topology
  choices are intent (FS-481); ASNs, peer addresses and other realization
  facts are inventory. Never smuggle one into the other.
- Do not parse intent shapes (nodes/uplinks/egress) in downstream layers;
  consume the upstream layer's normalized output.

## Rendered network topology is a production gate

- Every router/VM host profile must pass its own deployment facts into the
  platform binding: `deploymentHosts = producer.deploymentHostsFrom inventory`
  with `vmNicsPlatformBinding { inherit hostName vmNics deploymentHosts; ... }`.
  `s-router-neon-prod/renderers.nix` also keeps the fail-closed assertion that
  rejects missing `deployment.hosts.<host>.uplinks`.
- The canonical realization structural view reads `deploymentHosts`, `uplinks`
  and `transitBridges` only from the validated platform binding (FS-310/FS-982),
  not from raw CPM/inventory passthrough. Keep that ownership boundary: fix the
  host profile/binding, do not backport legacy passthrough into the renderer or
  model.
- Whenever a `*-prod` pin (especially `network-realization-model-prod` or
  `network-renderer-nixos-prod`) or platform-binding wiring changes, compare
  the previous known-good production image's `rendered-host.json` with the new
  image before switching, promoting, or rebooting. The new image must render:
  - non-empty `uplinks` and `transitBridges` (neon prod: `trunk` +
    `upstream-core`, and 11 transit bridges);
  - physical networkd units `20-eth0.network`, `20-eth1.network`,
    `30-br-lan-trunk.network`, `30-br-wan6.network`.
- An image whose rendered host topology is empty is a site-wide DoS even if its
  containers, Kea and the local `lan2` health veth pass. Never promote or boot
  it; keep the previous generation bootable for rollback.
- Evaluate/build pinned checkouts with `--no-write-lock-file
  --no-update-lock-file`; an unpinned lock rewrite changes bundle identities
  and defeats before/after comparison.

## Protected paths: prod and legacy-prod

The production and legacy production network surfaces are protected, so please
handle them with care. This covers, at minimum, `prod-network/prod/`,
`prod-network/current/`, any `*-prod` / `*-legacy-prod` flake inputs and pins,
and the `s-router-prod` / `s-router-legacy-prod` / `s-router-prod-*` /
`s-router-legacy-prod-*` host configs and their secrets.

- Please do not read, edit, delete, move, `git checkout`, `git restore`,
  `git stash`, or otherwise mutate these paths without **explicit, current,
  per-session permission** from the user that names the exact files. A general
  task, an earlier approval, or another file's approval doesn't cover these.
- There are two separate permissions, and both are needed:
  1. permission to **edit** the protected files, and
  2. permission to **push** the resulting commits.
- Without edit permission, treat these paths as read-only and leave them
  exactly as you found them. Please don't "restore", "fix", or "clean them up"
  as a side effect of another task.
- When in doubt, stop and ask. Touching these paths without permission is a
  bigger problem than leaving a task incomplete.

## SAT is operator-owned; please don't self-grant SSH access

- SAT on a real `-new` host (`s-router-cobalt-new`, `s-router-neon-new`, etc.)
  is an **explicit user validation step**, not an autonomous agent task. Agents
  should not run SAT, schedule SAT, or treat an emulated VM as SAT.
- The emulated environment is **HAT** (hardware acceptance test): real rendered
  routers/containers, fake ISP only, ephemeral test-only SOPS material, wired
  and emulated Wi-Fi clients. Please catch and prove everything in HAT first;
  only after HAT is green should the operator be asked to perform SAT.
- Agents and agent boxes (`s-agents`, `s-sigma`, `s-tau`, `codex-jail`,
  containers) should **never** add themselves or any other agent host to
  `authorized_keys`, `ssh-keys/`, host configs, `profiles.nixos.ssh.*`, or any
  production/new router host to gain access for tests or SAT.
- On `s-nodus` and `-new` routers only the operator keys (`l-esp`, `l-portal`)
  are allowed. Please don't expand that list without explicit, current,
  per-session user permission. If access is missing, stop and ask the
  operator.

## Git safety (applies to every repo, not just network-*)

Let's not discard work to "get back to a baseline" — the working tree is the
progress. Before reverting, stashing, or resetting anything:

- Run `git status --short` and `git diff` first and read them.
- Preserve the state: `git stash push` (or `git diff > /tmp/work.patch`).
- Only then apply the minimal revert/checkout for the specific file or hunk
  under investigation; avoid `git reset --hard` / `git clean -fd` /
  `git checkout -- .` on the whole tree.
- `rsync --delete` should also be preceded by capturing the destination state
  or scoping the sync to the exact files changed.

If the diagnosis is uncertain, capture the diff and show it before touching
anything — no guess-and-nuke.

### Branch upstream

- The `gh` repo always points to `main` (its default branch); keep it that way.
- `✗ no-upstream` in the zsh prompt just flags that the current branch has no
  upstream tracking branch. Fix it by pointing the branch at `main`:
  `git branch --set-upstream-to=origin/main`.

## Commit Messages

Conventional commits: `type(scope): description`

- `type`: `feat`, `fix`, `refactor`, `chore`, `WIP`
- `scope`: path-based, reflecting what part of the config changed. Examples:
  - `home-manager/{feature}` for home-manager features
  - `{host}` or `{host}/{service}` for host-specific: `l-envil`, `l-esp/ollama`, `s-tau/disko`
  - Just the component for shared/global: `overlays`, `impermanence`, `nebula`
- Message is lowercase, no period at end.

## Directory Structure

```
.
├── home-manager/           # Home Manager user config per host
│   ├── 01-general/         #   Shared feature modules (darkmode, editors, pdf-reader, …)
│   ├── 02-window-manager-i3/
│   ├── 03-window-manager-sway/
│   ├── 10-chat-programs/   #   Shared feature modules (matrix, …)
│   ├── {hostname}/         #   Per-host config (only real hosts)
│   │   ├── home.nix        #     Entry point
│   │   └── ...
├── nixos/                  # NixOS host configs
│   ├── laptop/             #   {l-hostname} hosts (l-envil, l-esp, l-portal, …)
│   │   └── {hostname}/
│   │       ├── default.nix
│   │       └── hardware/
│   ├── server/             #   {s-hostname} hosts (s-gamma, s-nodus, s-sigma, s-tau)
│   │   └── {hostname}/
│   └── virtual-machine/    #   VM hosts (nixos-shell-vm/, dedicated-vm/, nixos-anywhere/, …)
│       └── {vm-name}/
├── library/                # Importable NixOS modules
│   ├── imports.nix         #   Directory-scanning enabledImports discovery
│   ├── relative-repo.nix
│   ├── 01-general/         #   Feature modules (packages/, network/, desktop/, impermanence/, …)
│   ├── 02-window-manager-i3/
│   ├── 03-window-manager-sway/
│   ├── 10-vms/
│   └── 100-fabric-routing/
├── modules/                # Custom NixOS & HM modules; exported by flake.nix
│                           #   (nixosModules/homeManagerModules) and imported directly
│                           #   from profiles/ -- not "unused"
├── overlays/               # Package overlays and patches
│   ├── default.nix         #   Aggregates all overlays
│   ├── additions.nix       #   Custom packages from ./pkgs
│   ├── modifications.nix   #   Patched packages (xlayoutdisplay, libvirt, etc.)
│   ├── unstable-packages.nix  # pkgs.unstable with ollama/python workarounds
├── pkgs/                   # Custom package derivations
├── patches/                # Patch files referenced by overlays
├── profiles/               # Composable config profiles
│   ├── default.nix         #   Hand-maintained registry of all profiles
│   ├── mail/               #   Mail inventory / mailbox sets
│   ├── nixos/              #   NixOS profiles (base, boot, core, desktop, gaming, …)
│   └── home-manager/       #   HM profiles (desktop, mail, agents, …)
├── secrets/                # SOPS-encrypted secrets (FLAT: secrets/*.yaml, no subdirs)
├── prod-network/           # Network intent/inventory trees + prod-pin scripts
│   ├── prod/               #   Protected production surface
│   ├── current/            #   Protected production surface
│   ├── testing/            #   Testing model (intent*.nix, inventory*.nix)
│   └── cobalt/             #   Cobalt model
├── scripts/                # Guard scripts (check-prod-paths.sh, check-prod-pins.sh, …)
├── ci/                     # CI-side pins (prod-pins.lock)
├── docs/                   # Repo documentation
├── dev-updaters/           # Update/deploy helper scripts
├── hardware-tools/         # Hardware tools (dev-smc)
├── ssh-keys/
├── .github/workflows/      # CI workflows
├── flake.nix               # Flake entry point
└── .sops.yaml              # SOPS encryption keys
```

## Code Style

- **Formatter**: nixpkgs-fmt. Run `nix fmt` (the flake-provided `fmt-nix-only`
  app, which invokes nixpkgs-fmt on `.` or on explicit `.nix` file args). The
  pre-commit hook uses the same nixpkgs-fmt over the staged `.nix` files, so
  `nix fmt <files>` and a commit agree. ALWAYS format after edits. Never format
  unmodified files.
- **Indentation**: 2 spaces, no tabs.
- **Line endings**: LF, final newline, trimmed trailing whitespace.
- **Nix conventions**:
  - Top-level modules are functions taking `{pkgs, lib, config, inputs, ...}`.
  - Use `lib` from `nixpkgs.lib // home-manager.lib` (merged, already in `outputs.lib`).
  - Feature-flag modules use a `default.nix` with a boolean `enable` option gating imports.
  - Prefer `lib.mkOption` / `lib.mkEnableOption` for new options.
  - Overlays with external dependencies (inputs, relativeRepo) use a context wrapper: `{ inputs }: final: prev: { ... }`.
  - Plain overlays (no deps) are bare `final: prev: { ... }`.
  - **Never use `lib.mkForce` in `-new` router fixtures/prefixes**
    (`*-new`, `-new/`, `cobalt-router-new`, `s-router-neon-new`, etc.).
    Resolve conflicting option values in the owning module/binding or by
    fixing the base declaration; a `-new` fixture must reflect real rendered
    behavior, not mask a conflict with `mkForce`. Existing `mkForce` in a
    `-new` prefix is a defect to remove when touching that fixture.

## Secrets

- Managed with **sops-nix**, keys defined in `.sops.yaml`.
- `secrets/` is **flat** — there are no `common/` or `hosts/` subdirectories.
  Per-host files are named `secrets/{hostname}-{purpose}.yaml` (file extension may
  be `.env` or `.yaml`), e.g. `l-envil-default.yaml` or `s-tau-*.yaml`. Recipients
  are selected by the `path_regex` entries in `.sops.yaml`, not by directory.
  Shared-across-hosts files use the same flat layout (e.g. `mail-account-*.yaml`,
  `mailbox-*.yaml`, `general-*.yaml`).
- All recipients are **age** identities declared in `.sops.yaml` (derived from
  SSH ed25519 keys via `ssh-to-age`, see `secrets/generate-sops-keys.sh`).
  There are no PGP recipients; the identity for this machine lives in
  `~/.config/sops/age/keys.txt`.
- Please **never** read secret values into context. Ask the user to read them,
  or use pipes and redirection so they don't appear in model-visible output,
  process arguments, or command history.
- When writing SOPS secrets through a pipeline, verify success without revealing
  the values. For example, check exit statuses and compare byte counts or hashes
  (`wc`, `sha256sum`) while keeping secret-bearing output out of context.

## Pre-push Privacy Checks

- Please **never** commit or publish an unredacted public IPv4 address or an
  IPv6 address from the current public subnet.
- RFC1918 IPv4 addresses and IPv6 ULA addresses are private infrastructure and
  are allowed; do not treat them as public-address findings.
- Before every push, discover the current public addresses without printing them
  (`curl -4 -fsS https://ifconfig.me` with `https://ifconfig.co` as fallback,
  and the same for IPv6). Check the exact IPv4 address and derive
  the IPv6 network using the known delegated prefix, or conservatively `/64`
  when the delegated prefix is unknown. Normalize candidate IPv6 addresses and
  test subnet membership; a textual prefix grep alone is insufficient.
- Build a private denylist through pipes from the relevant decrypted SOPS files.
  Include personal names, account and email local parts, domains, email
  addresses, hostnames, public IP addresses, and other identity-bearing values.
  Do not hardcode that denylist in this file or expose its values in
  model-visible output, process arguments, command history, or insecure temporary
  files.
- Before every push, scan case-insensitively across the complete candidate tree,
  every outgoing commit, and staged changes for the public addresses and private
  denylist. Report only redacted file and line locations; never print the matched
  value.
- The versioned `.githooks/pre-push` performs this scan. Keep
  `core.hooksPath = .githooks`, do not bypass the hook, and treat a failed scan
  as a failed push.
- The private denylist is **scoped to what the pushing host can decrypt**, and
  that scoping is correct rather than a gap. A value can only reach a plaintext
  location through something that already knew it; a host that is not a SOPS
  recipient of a privacy source does not know that source's values and therefore
  cannot introduce them into a commit. For that host the denylist is complete
  over the values it could plausibly leak. Do **not** widen `.sops.yaml`
  recipients so a non-admin host can "pass" the gate: handing an agent or sandbox
  host personal identity values to make a check pass is strictly worse privacy
  than the scoping it replaces.
- The following checks are **unconditional** and do not depend on decryption:
  public address discovery, the global-IP-literal rule, the requirement that
  every tracked non-SOPS-helper file under `secrets/` is SOPS-encrypted, and the
  requirement that SOPS files being pushed contain no plaintext. These must run
  and must be able to fail the push on every host, including a host that decrypts
  nothing.
- Refuse the push when the denylist is *empty* while sources were readable, or
  when `sops` itself is unusable. "This host is not a recipient of these sources"
  and "this host has no usable SOPS identity at all" are different situations and
  the hook must keep reporting which one applied, so a partially-readable scan is
  never mistaken for a complete one.
- If address discovery fails, if a tracked secret file is not encrypted, or if
  any scan finds a match: stop and do not push. If SOPS decryption of *some*
  privacy sources is impossible on this host, the push may proceed on the
  scoped denylist, and the hook must name the sources it could not read.

## Infra service-failure alerts (fast path — no need to scan/reverse the repo)

For "if an infrastructure service fails, send mail to the operator/PROD_DOMAIN
recipient", there's no need to search or evaluate the whole tree — just use the
existing wired path:

- Infra checks + alert loop: `profiles/nixos/mail/lane.nix`
  (`local.mail.lane.infraChecks`, `mail-lane-infra.*`) and
  `profiles/nixos/mail/mail-lane.py` (`infra-check`,
  `run_declarative_check`, `send_lane_alert`).
- Per-machine status updates: `profiles/nixos/mail/status-report.nix`
  (`local.mail.statusReport`), wired on `s-sigma`, `s-tau` (including the local
  `nixos-shell-vm-fleet-check`) and `s-agents`. Each host runs its checks
  locally and mails from its own SOPS mailbox account
  (`secrets/mail-account-<hostname>.yaml`) to the issue inbox resolved at
  runtime (`--issue-mailbox-only`); no central SSH probe or hardcoded address.
- Recipient/domain: already encrypted in `secrets/mailbox-011.yaml` key
  `mailbox/env` (`MAILBOX_DOMAIN`, `MAILBOX_CATCHALL`,
  `MAILBOX_STATUS_REPORT_LOCALPART`), materialized as
  `/run/secrets/mail-lane-mailbox-env` or `/run/secrets/mail-status-mailbox-env`;
  `secret-alert-mail.py` resolves the operator/infra/issue recipients from it.
  Do not duplicate the address/domain in a new secret or hardcode it in
  repo/docs/tests/logs.
- Never print decrypted secret values into context, logs, tests, docs or argv.
  Inspect key names only when needed. If a new key/file is truly required, use
  `sops edit`, keep it under an existing `.sops.yaml` rule that includes the
  `s-agents` recipients (`s-agents.*.yaml`, `mailbox-*`, `mail-account-*`), and
  run `sops updatekeys -y <file>`.
- The canonical Pxxx queue lives in the private `esp0xdeadbeef/agent-queue`
  repo (`agent-queue/queue.json`, `priority: "P000"`, `branch: "main"`,
  direct-main allowed); validate there with
  `python3 scripts/check-agent-queue-json.py agent-queue/queue.json`. Lane and
  worker docs (`agent-queue/README.md`, `docs/p0xx-breakglass.md`,
  `docs/agent-watchers.md`) live in that private repo; do not copy the queue
  or those docs back into nixos.
- Targeted checks only: `python3 profiles/nixos/mail/mail-lane.py --selftest`,
  `python3 nixos/virtual-machine/nixos-shell-vm/s-agents/secret-alert-mail.py --selftest`,
  and the queue validator. No whole-repo eval/build/grep or deploy.

## Changes to s-agents itself (self-deployment)

When a change affects `s-agents` itself (its NixOS config, services,
agent-queue/verifier scripts, watchers, or anything running on it), pushing to
`main` is not the end of the change. Update the deployment source for wherever
`s-agents` is actually running at that moment and admit/roll out the new
revision there, so a later host rebuild, VM restart, or rollout cannot bring
back the old behavior:

- Currently `s-agents` runs as a nixos-shell VM on `s-sigma`: update the
  `s-sigma` nixos checkout to the intended `main` revision, activate/build the
  host generation (or `vm-update s-agents <checkout>`), then roll out with
  `sudo vm-rollout s-agents` and verify `sudo vm-status s-agents`.
- Do not assume the host is always `s-sigma`: if `s-agents` later runs
  elsewhere (for example in k3s), update that deployment source and rollout
  path instead, using the current deployment docs for that host.
- Update the deployment source before rolling out; a one-off `vm-update` from a
  temporary rsynced directory does not keep a future host-generation rollout
  on the fix.
- Follow the queue drain/authorization and boot/decryption/fallback gate in
  the private `agent-queue` repo (`docs/p0xx-breakglass.md`).

## Checking

- Prefer `rg` (ripgrep) over `grep` for code search — `grep` is slow on this
  tree. `grep` is still allowed when `rg` isn't suitable.
- Format touched Nix files with `nix fmt` (runs nixpkgs-fmt on all .nix files, or on explicit file args).
- Run `nix flake check --all-systems` after meaningful Nix changes.

### Failing tests are our responsibility too

When a test suite in any repo reports failures, they're ours to resolve. Please
don't triage them away as pre-existing, pinned, environmental, or out of scope.

- Establish the delta anyway (stash your change, re-run, compare) so you know
  exactly which failures your change introduced — but that's for attribution,
  not for dismissal. The baseline failures still get fixed.
- Fix each failure **from within the context of the specific FS item / owning
  layer document it is testing**. The test encodes a contract; find the owning
  FS item and make the owning code satisfy it.
- If the documentation the test asserts is stale, no longer relevant, or
  contradicts the current URS/FS, **update the documentation** (and the test)
  to the current contract — please don't bend the code to an obsolete spec, and
  don't delete or weaken the test to make the suite green.
- A test that passes only because it stopped asserting isn't fixed.

Please don't run `nixos-rebuild switch` or other apply/deploy commands unless
the user explicitly asks for that.

## Tool documentation

When you need to know a tool's configuration syntax, option names, or data
formats (kea, radvd, hostapd, …), the package docs/examples are authoritative —
no need to guess. Pull the package into a shell and read its `share/doc` tree:

```bash
nix shell nixpkgs#kea -c bash -c 'which kea-dhcp4'
# then inspect <store-path>/share/doc/kea/ (e.g. examples/kea4/all-options.json)
```

Examples live under `<store-path>/share/doc/<pkg>/` and are authoritative for
exact option names and formats (kea's `all-options.json` documents every DHCP
option, including classless-static-route 121's `dst - router` dash format).

## Nix eval

When verifying config output before deploying:

- NixOS config: `nixosConfigurations.<host>.config.<path>`
- Home-manager (managed by NixOS): `nixosConfigurations.<host>.config.home-manager.users.<user>.<path>`
- Specialised HM variant: `nixosConfigurations.<host>.config.home-manager.users.<user>.specialisation.<variant>.config.<path>`
- `nix build <path>.source --no-link --print-out-paths` to get the built file
- `nix eval <path> --json` to inspect raw attribute values

## Debugging the network-* layers

When a rendered/canonical output is wrong, please don't edit a downstream
layer and re-check the final NixOS output. Evaluate one layer at a time and
confirm which layer first produces the wrong value (first-wrong-layer). The
intent is the same input at every layer; each layer adds its own contract.

**The lock shadows `--override-input`.** `nix eval` on this flake resolves
`network-*` inputs through `flake.lock` (and any `follows`), so a dirty
`--override-input path:...` may be ignored and you will silently test the pinned
rev. To evaluate a *local* change to a `network-*` repo, copy it to a fresh
dirty-free path and point the override there (or `nix flake lock --update-input`):

```bash
rm -rf /tmp/cpm-verify && cp -r ~/github/network-control-plane-model /tmp/cpm-verify
rm -rf /tmp/cpm-verify/.git   # drop the lock so path: uses the working tree
```

A quick way to prove a file is on the live path at all: delete it and re-eval —
if nothing breaks, the layer you are editing is not the evaluated one.

### Example 1 — compiler output only (no inventory)

Check what the compiler emits for the intent before NFM/CPM touch it:

```bash
cd ~/github/network-compiler
nix eval --impure --json --expr '
  let f = builtins.getFlake (toString ./.);
      out = f.lib.compile "x86_64-linux"
        (import ~/github/nixos/prod-network/testing/intent-neon.nix);
      rels = out.sites.esp0xdeadbeef.neon.relations;
  in builtins.map (r: r.source.id) (builtins.filter (r: r ? publicIngressTupleAuthority) rels)'
```

### Example 2 — direct CPM output (intent + inventory)

Bypass the flake/lock entirely and call the CPM on a local copy, so you see the
canonical output for the exact intent+inventory pair:

```bash
nix eval --refresh --impure --json --expr '
  let cpm = (builtins.getFlake "/tmp/cpm-verify").libBySystem.x86_64-linux;
      b = cpm.compileAndBuild {
        input = import ~/github/nixos/prod-network/testing/intent-neon.nix;
        inventory = import ~/github/nixos/prod-network/testing/inventory-neon.nix { };
      };
      core = b.control_plane_model.data.esp0xdeadbeef.neon.runtimeTargets."esp0xdeadbeef-neon-core";
  in builtins.map (r: r.sourceTranslation.address or "none") (core.natIntent.publicIngress or [ ])'
```

The same shape works per layer: compiler (`f.lib.compile`), forwarding model,
control-plane model (above), realization model, then the renderer. Fix the
highest layer that first deviates, not the renderer that finally reports it.

## Updating fetchurl packages

When a fetchurl-based derivation fails because the upstream URL 404s (Dell, etc.):

1. Find the new version:
   - For a directory listing: `curl -fsSL "<base-url>/" | rg -o '<pattern>' | sort -V | tail -5`
2. Get the new hash: `nix-prefetch-url "<new-url>"`
   - The second line of output is the base32 Nix hash.
   - Convert to SRI: `nix hash to-sri --type sha256 <base32-hash>`
   - Or just let the build fail — the error message gives the correct SRI hash directly.
3. Update `version`, `url`, and `hash` in the derivation.
4. Verify: `nix build .#<package> --no-link`
