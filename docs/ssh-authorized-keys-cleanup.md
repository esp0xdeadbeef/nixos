# SSH authorized_keys cleanup

This change makes persisted/imperative `authorized_keys` overrides go away
through declarative NixOS activation, with a lockout guard that refuses to
remove a fallback unless the corresponding Nix-store key set exists and is
non-empty. The module lives in `profiles/nixos/ssh/authorized-keys-cleanup.nix`
with the runtime helper in `profiles/nixos/ssh/authorized-keys-cleanup.sh`.

## What the cleanup does

- Authoritative keys are the store-generated
  `environment.etc."ssh/authorized_keys.d/<user>"` sources.
- `system.activationScripts.cleanupAuthorizedKeys` (ordered after `etc`):
  - materializes declarative entries into the persisted
    `/persist/etc/ssh/authorized_keys.d` directory when that directory exists;
  - removes stale/manual entries from both live `/etc/ssh/authorized_keys.d`
    and `/persist/etc/ssh/authorized_keys.d`, keeping every declarative entry;
  - removes `/persist/home/*/.ssh/authorized_keys`,
    `/home/*/.ssh/authorized_keys`, `/persist/root/.ssh/authorized_keys` and
    `/root/.ssh/authorized_keys` only when that user has a non-empty
    declarative store key file (or root has no declarative key and root login
    is disabled).
- It aborts before deleting anything if neither `deadbeef` nor `root` has a
  non-empty declarative store key file, and preserves any user's home file when
  that user has no declarative key set.
- `systemd.tmpfiles.rules` applies the same per-user condition at boot so a
  persisted copy is not recreated/preserved, while unkeyed users and
  root-login-enabled hosts without declarative root keys are untouched.

Enablement:

- `lib.mkDefault true` in `profiles.nixos.impermanence.default` and
  `profiles.nixos.impermanence.minimal` covers `l-envil`, `l-esp`, `l-portal`,
  `l-portal-unstable`, `s-delta`, `s-gamma`, `s-nodus`,
  `s-nodus-nixos-hardware`, `s-sigma`, `s-tau`, `s-agents` and
  `s-llm-inference`.
- Explicit enable/import in the non-protected persistent VM configs:
  `s-gameserver`, `s-infra`, `s-k3s-sigma`, `s-k3s-tau`,
  `s-mail-classifier`, `s-nebula`, `s-nebula-garnet`, `s-test`,
  `s-test-l-esp`, `l-envil-llm-jail` and `hetz-test` (root-keyed test host).
  `s-ap-nighthawk`, `s-nebula-cobalt` and `s-llm` are deliberately skipped:
  their configs have OpenSSH/declarative authorized_keys disabled or no
  declarative deadbeef/root key set, so there is no store key file to guard
  cleanup against; no imperative override was removed there.
- Protected production surfaces are deliberately not touched: `*-prod`
  (`s-k3s-sigma-prod`, `s-k3s-tau-prod`, `s-router-neon-prod`,
  `s-router-legacy-prod`), `prod-network/prod|current`, and the shared
  `s-router-*` sandbox shapes whose host-config profile is also consumed by
  production routers. No protected path is edited by this change.

`l-envil`'s declarative `deadbeef` key set was widened to the operators that
were previously carried only in its imperative home file:
`trustedKeysForAll [ "s-agents" "l-portal" "l-esp" "l-envil" ]`.

## Live inventory (read-only, 2026-12-29)

Only read-only checks were run; no host was deployed or rebooted by this pass,
and no private key material was read or printed. Hashes are compared by file
equality against `/run/current-system`; only paths/counts/status are recorded.

| Box / reachability | Store-generated keys | Persisted/live copies | Classification / action |
|---|---|---|---|
| `s-agents` (local) | generation `20261223.a70507a`; store `deadbeef` matches `/etc` and `/persist/etc` authorized_keys.d | no `/persist/home/*/.ssh/authorized_keys` or `/persist/root/.ssh/authorized_keys`; stale persisted `/etc/ssh/authorized_keys.d/root` remains while the store has no root key and root SSH is disabled | Cleanup is enabled declaratively; the stale root file is removed on the next `s-agents` VM image rollout (never self-run `nixos-rebuild` inside the VM). |
| `s-sigma` (reachable) | generation `20261223.a70507a`; store `deadbeef` differs from `/etc` + `/persist/etc` override; `nix-ssh` matches | `/etc` and `/persist/etc` `authorized_keys.d/deadbeef` are stale overrides; `nix-ssh.bak-1791309211` is stale; `/persist/home/deadbeef/.ssh/authorized_keys` and `/home/deadbeef/.ssh/authorized_keys` present (1 line each) | Needs a canary rollout of this config; activation will keep store keys, remove stale `.bak` and home files. Until then the persisted override remains in place. |
| `s-test` (reachable) | generation `20261223.a70507a`; store `deadbeef` and `root` match `/etc` exactly | no `/persist/etc/ssh/authorized_keys.d`; no home/root `authorized_keys` files | Already store-only; cleanup is enabled so future drift is removed. |
| `s-gamma`, `s-delta`, `s-nodus`, `s-nodus-nixos-hardware` | declarative configs evaluate with `s-agents` plus operator keys (`s-nodus*`: `l-portal`, `l-esp`, `s-agents`; servers: `l-portal`, `l-esp`, `l-esp-root`, `s-agents`) | not reachable during the 2026-12-29 read-only check (connection timed out) | No manual copy touched; cleanup enabled declaratively for next deploy/inventory. |
| `l-envil`, `l-esp` | declarative configs include `s-agents` and operator keys | not reachable during the 2026-12-29 read-only check (connection timed out) | No manual copy touched; cleanup enabled declaratively for next deploy/inventory. The `l-envil` operator keyset fix is declarative in this change. |
| `l-portal`, `l-portal-unstable`, `s-tau`, `s-llm-inference` and the other explicitly enabled VMs | declarative configs evaluate to include `s-agents`/operator keys | not individually reachable in this pass | Cleanup enabled declaratively; verify declarative store login before removing any remaining override on deploy. |

Protected boxes intentionally skipped (no read/edit/deploy/inventory):
`prod-network/prod/`, `prod-network/current/`, the `*-prod` /
`*-legacy-prod` router configs and secrets, `s-k3s-*-prod`,
`s-router-neon-prod`, `s-router-legacy-prod`, and the shared `s-router-*`
sandbox shapes.

## Rollout, grace, rollback and lockout safeguards

- **Canary first:** deploy one non-hypervisor host first (for example a test
  VM or laptop), confirm a fresh session from `s-agents` and an independent
  operator path (plus `sudo -n id -un` where applicable), then reboot and repeat
  before moving to `s-sigma`/servers. Do not run `nixos-rebuild switch`/`boot`
  inside `s-agents` or another nixos-shell VM; use the hypervisor rollout path
  from `docs/p0-breakglass.md`.
- **Grace period:** existing `ssh-keys/manifest.json` `previous` generations
  stay trusted; no key generation is pruned here.
- **Rollback:** previous NixOS generations and boot entries remain available
  (`nixos-rebuild switch --rollback` or previous boot entry). Removed manual
  overrides are deliberately not restored; restore any needed grant through
  `ssh-keys/manifest.json` and declarative host config.
- **Lockout safeguards:** evaluation asserts a declarative store login key set
  exists (deadbeef, or root when root login is enabled); the runtime script
  aborts before deletion if both are missing/empty, preserves unkeyed users'
  files, and only removes root's home file when root login is disabled or a
  declarative root key exists. `tmpfiles.rules` only targets users that pass
  the same declarative-key condition.

## Verification

```sh
scripts/test-ssh-authorized-keys-cleanup.sh
nix eval --json .#nixosConfigurations.l-envil.config.users.users.deadbeef.openssh.authorizedKeys.keys
nix eval --json .#nixosConfigurations.s-sigma.config.users.users.deadbeef.openssh.authorizedKeys.keys
```

The shell self-test covers cleanup of stale `authorized_keys.d` entries and
home/root overrides, preservation/re-materialization of store-generated keys,
abort-before-delete when the declarative key files are missing, root fallback
preservation when root login is enabled without a store root key, a root-keyed
host without deadbeef keys, and preservation of another user's file when no
declarative key exists.
