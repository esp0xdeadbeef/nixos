# SSH authorized_keys cleanup

This change removes persisted/imperative `authorized_keys` overrides through
declarative NixOS activation, with a lockout guard that refuses to remove a
fallback unless the corresponding Nix-store key set exists and is non-empty.
The module lives in `profiles/nixos/ssh/authorized-keys-cleanup.nix` with the
runtime helper in `profiles/nixos/ssh/authorized-keys-cleanup.sh`.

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

Declarative keysets were completed by moving keys that were already present in
imperative home files into the existing manifest-backed trust sets (no new SSH
identities were created or added to `ssh-keys/manifest.json`):

- `l-envil` and `l-esp` `deadbeef`:
  `trustedKeysForAll [ "s-agents" "l-portal" "l-esp" "l-envil" ]`.
- `s-nodus` / `s-nodus-nixos-hardware` `deadbeef`:
  `trustedKeysForAll [ "l-portal" "l-esp" "s-sigma" "s-agents" ]`.

## Live inventory and rollout evidence (2026-12-29)

Only read-only checks and the declarative rollouts below were run; no private
key material was read or printed. File comparisons are byte equality against
`/run/current-system/etc/ssh/authorized_keys.d`.

| Box | Before cleanup | Action / after cleanup |
|---|---|---|
| `l-envil` | Old gen `20261223.a70507a`; store `deadbeef` had only the 2 s-agents keys; imperative `/persist/home/deadbeef/.ssh/authorized_keys` (and bound `/home/...`) carried `rekey-l-esp-user-2026-12-21`; `/etc` and `/persist/etc` matched the old 2-key store. | Canary: switched to new generation (`20261228.c0e0185`), then rebooted. Activation removed the manual home file; `/etc` + `/persist/etc` now match the store's 8 keys (`s-agents`, `l-portal`, `l-esp`, `l-envil` active+previous). Fresh sessions after reboot worked from `s-agents` (`deadbeef` + `sudo -n id -un` = root) and from `l-esp`'s operator key; `l-envil` root home files absent when checked with sudo. Store/root and `/persist` copies stayed clean after reboot. |
| `l-esp` | Old gen `20261223.a70507a`; store `deadbeef` had only 2 s-agents keys, root had 8 keys; manual home file had 5 keys (l-envil active/previous + old/unmanaged keys); `/etc`/persist matched old store. | Switched to `iyamr7dwl92x8kdanxwhvj8az6q04rk7-nixos-system-l-esp-26.11.20261228.c0e0185`; activation removed the manual home file. After switch `/etc` and `/persist/etc` `deadbeef`, `root`, `nix-ssh` all match the store (deadbeef=8, root=8, nix-ssh=12). Fresh sessions work from `s-agents`, from `l-envil`'s operator key, and root fallback from `l-esp`'s own key (`root@127.0.0.1`). Not rebooted in this pass (the canary `l-envil` covered reboot persistence). |
| `s-nodus` | Gen `20261228.c0e0185`; store `deadbeef` had 6 keys; stale `/etc/ssh/authorized_keys.d/deadbeef.bak`; manual `/home/deadbeef/.ssh/authorized_keys` carried `rekey-s-sigma-user-2026-12-21`; no `/persist/etc/ssh/authorized_keys.d`. | Deployed from x86_64 `l-esp` with `scripts/deploy-cross.sh boot` then `switch` for `.#s-nodus-cross-x86_64` (`--no-reexec`); activation removed stale `deadbeef.bak` and the manual home file. Store now has 8 keys including `s-sigma`; `/etc` has only `deadbeef` matching the store; no manual `/home`/`/persist/home` files. Fresh sessions work from `s-agents` (`deadbeef` + sudo = root) and `l-esp`; rendered containers were restarted by the switch and `container@core.service`/`container@tang.service` are active. Not rebooted (production router host). |
| `s-test` | Unchanged `20261223.a70507a`; store `deadbeef` (10) and `root` (2) matched `/etc` exactly; no persisted authorized_keys.d, no home/root manual files. | Already store-only; cleanup is enabled declaratively for future drift. No live changes needed. |
| `s-sigma` | Still on `20261223.a70507a`; `/etc` + `/persist/etc` `authorized_keys.d/deadbeef` differ from the 8-key store; stale `nix-ssh.bak-1791309211`; `/home` + `/persist/home` `authorized_keys` present with `s-nodus@board`. | Not cleaned live yet: switching s-sigma from inside s-agents would restart the s-agents VM running this session, and s-sigma full config eval is slow; cleanup is enabled declaratively and will apply on the next operator rollout. |
| `s-agents` | Local `20261223.a70507a`; store `deadbeef` matches `/etc` and `/persist/etc`; stale `/etc` + `/persist/etc` `authorized_keys.d/root` remains while the store has no root key and root SSH is disabled; no home/root manual files. | Cleanup is enabled declaratively; the stale root entry will be removed on the next VM image rollout (never self-run `nixos-rebuild` inside the VM). |
| `s-gamma`, `s-delta`, `s-nodus-nixos-hardware`, `l-portal`, `l-portal-unstable`, `s-tau`, `s-llm-inference` and other enabled hosts | Declarative configs evaluate with s-agents/operator keys (see keyset changes above where applicable). | Not reachable from s-agents during the 2026-12-29 read-only checks (connection timed out); no manual copies touched; cleanup enabled declaratively for next deploy/inventory. |

Protected boxes intentionally skipped (no read/edit/deploy/inventory):
`prod-network/prod/`, `prod-network/current/`, the `*-prod` /
`*-legacy-prod` router configs and secrets, `s-k3s-*-prod`,
`s-router-neon-prod`, `s-router-legacy-prod`, and the shared `s-router-*`
sandbox shapes.

## Rollout, grace, rollback and lockout safeguards

- **Canary first:** `l-envil` was switched and rebooted; fresh `s-agents`,
  `l-esp` operator, and sudo/root checks passed before and after reboot. Then
  `l-esp` and `s-nodus` were rolled out and re-tested. `s-sigma` and
  `s-agents` remain for an operator/staged rollout because of their VM hosting
  relationship.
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
