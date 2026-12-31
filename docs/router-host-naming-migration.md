# Router host naming migration — operator checklist

Status: **plan only. Nothing in this document has been executed.**

The migration renames the router host shapes so the production/test suffix
matches reality (`s-router-prod` → `s-router-neon-prod`,
`s-router-neon` → `s-router-neon-new`, and the remaining shapes listed below).
It touches protected production surfaces, so **no step in this plan may be
executed without explicit, current, per-session operator permission naming the
exact protected files and a rebuild window**. Permission for one file is not
permission for another; permission to edit is separate from permission to push
(AGENTS.md, "Protected paths: prod and legacy-prod (absolute rule)").

Verified against the tree as of the commit that adds this file. Paths below are
the exact paths discovered in this repository, not guesses.

## 1. Host discovery table

`flake.nix` discovers hosts from structural roots (`hostRoots`): `nixos/server`,
`nixos/laptop`, `nixos/virtual-machine/nixos-shell-vm`,
`nixos/virtual-machine/dedicated-vm`, `nixos/virtual-machine/nixos-anywhere`.
Consequently the flake `nixosConfigurations.<name>` attribute is the
directory name, and `nixos/virtual-machine/old/` is **not** a flake root
(`old/s-router-hetz` has no configuration).

| shape | config directory | nixosConfiguration attr | VM inventory entry |
| --- | --- | --- | --- |
| `s-router-neon-prod` | `nixos/virtual-machine/nixos-shell-vm/s-router-neon-prod/` (`default.nix`, `nixpkgs.nix`, `renderers.nix`) | `nixosConfigurations.s-router-neon-prod` (+ `-cross-aarch64` if the host system is aarch64) | `nixos/server/nixos-shell-vm-inventory.nix` — `name = "s-router-neon-prod"`, health check via `qgaSocketFor "s-router-neon-prod"`, `activation.rolloutCandidateOnGuestShutdown = true` |
| `s-router-neon-new` | `nixos/virtual-machine/nixos-shell-vm/s-router-neon-new/` (`default.nix`, `renderers.nix`) | `nixosConfigurations.s-router-neon-new` | `nixos/server/nixos-shell-vm-inventory.nix` — `name = "s-router-neon-new"` ("never auto-starts"; exempt in `profiles/nixos/testing-lane.nix` `alwaysOnTestExemptInstances`) |
| `s-router-legacy-prod` | `nixos/virtual-machine/nixos-shell-vm/s-router-legacy-prod/` (`default.nix`, `nixpkgs.nix`, `renderers.nix`) | `nixosConfigurations.s-router-legacy-prod` | `nixos/server/nixos-shell-vm-inventory.nix` — `name = "s-router-legacy-prod"`, health check, `rolloutCandidateOnGuestShutdown = true` |
| `s-router-clab` | `nixos/virtual-machine/nixos-shell-vm/s-router-clab/` (`default.nix`, `renderers.nix`, `sops.nix`) | `nixosConfigurations.s-router-clab` | `nixos/server/nixos-shell-vm-inventory.nix` — `name = "s-router-clab"`, `activation.refreshPins = true` |
| `s-router-nixos` | `nixos/virtual-machine/nixos-shell-vm/s-router-nixos/` (`default.nix`, `renderers.nix`, `sops.nix`) | `nixosConfigurations.s-router-nixos` | `nixos/server/nixos-shell-vm-inventory.nix` — `name = "s-router-nixos"`, `refreshPins = true`; also `vhostNics.s-router-nixos` (taps nic0..nic5 on `vmbr4`) |
| `s-router-test-clients` | `nixos/virtual-machine/nixos-shell-vm/s-router-test-clients/` (`default.nix`, `sops.nix`) | `nixosConfigurations.s-router-test-clients` | `nixos/server/nixos-shell-vm-inventory.nix` — `name = "s-router-test-clients"`, `refreshPins = true` |
| `s-router-vpn-egress` | `nixos/virtual-machine/nixos-shell-vm/s-router-vpn-egress/` (`default.nix`, `container-settings.nix`, `host-network.nix`, `container/*`, `overwrites.nix`, `start-vpn-egress-containers.nix`, `vm-settings.nix`) | `nixosConfigurations.s-router-vpn-egress` | `nixos/server/nixos-shell-vm-inventory.nix` — `name = "s-router-vpn-egress"` (`s-router-vpn-egress` also appears in `startOnBootInstances` on `s-sigma`) |
| `s-router-hetz` | `nixos/virtual-machine/old/s-router-hetz/` (`default.nix`, `disko.nix`, `hardware.nix`, `machine-base.nix`, `renderers.nix`) | none — retired, outside `hostRoots` | none |
| `s-router-cobalt*` | **not a host directory**; the cobalt router shapes are model-only in this repo (network-* layers and `prod-network/cobalt/`); no `nixos/virtual-machine/.../s-router-cobalt` directory exists | none | none |

Also relevant to discovery (read-only inventory):

- `nixos/server/s-sigma/nixos-shell-servers/servers.nix` — `startOnBootInstances`
  (includes `s-router-vpn-egress`); carrier control
  `services.nixosShellVmManager.carrierControls.eno1-router-vms.instances = [ "s-router-neon-prod" ]`
  in `nixos/server/s-sigma/nixos-shell-servers/default.nix` and
  `nixos/server/s-tau/nixos-shell-servers/default.nix` (both list
  `s-router-neon-prod`).
- `nixos/server/nixos-shell-vm-inventory.nix` line 16:
  `prodInventory = import (relativeRepo.module "prod-network/current/inventory-neon.nix") { hostName = "s-router-prod"; }`
  — the retired `s-router-prod` device identity is deliberately still in use by
  the live router (see `scripts/check-prod-paths.sh` header).

## 2. Target mapping

| old name | target name | notes |
| --- | --- | --- |
| `s-router-prod` (retired) | `s-router-neon-prod` | directory already exists; `s-router-prod` appears only as the legacy device identity in `nixos/server/nixos-shell-vm-inventory.nix` and `prod-network/{prod,current}/inventory-neon.nix` (`hostName = "s-router-prod"`), and in `prod-network/{prod,current,testing}/neon-reservations.nix`. **Do not** rename the device identity inside `prod-network/prod` or `prod-network/current` without permission. |
| `s-router-neon` | `s-router-neon-new` | `s-router-neon` exists only in `.sops.yaml` anchors/path rules (`&s-router-neon`, `&s-router-neon-420a96e6`, rule `^(secrets/)*s-router-neon.*`) and in `secrets/s-router-neon-nebula-garnet.yaml`; the host directory is already `s-router-neon-new`. |
| `s-router-neon-prod` | `s-router-neon-prod` (unchanged) | the live production router; keep name. |
| `s-router-legacy-prod` | `s-router-legacy-prod` (unchanged) | legacy fallback; keep name. |
| `s-router-clab` | `s-router-clab` (unchanged) | lab router. |
| `s-router-nixos` | `s-router-nixos` (unchanged) | lab router with `vhostNics`. |
| `s-router-test-clients` | `s-router-test-clients` (unchanged) | test clients. |
| `s-router-vpn-egress` | `s-router-vpn-egress` (unchanged) | VPN egress. |
| `s-router-hetz` | retired | old tree only. |

A rename is not a `mv` alone. Every consumer below must be updated in one
staged change, verified, and only then the old name removed.

## 3. SOPS path rules and age anchors (`.sops.yaml`)

Flat secrets contract: per-host files are `secrets/<host>*.yaml` (no
`common/` or `hosts/` subdirectories; `path_regex` entries select recipients).

Host-name matches in `.sops.yaml` (anchors at the top, rules below):

| host shape | anchor(s) | `path_regex` rule |
| --- | --- | --- |
| `s-router-neon-prod` | `&s-router-neon-prod`, `&s-router-core`, `&s-router-core-f458fcde`, `&s-router-legacy-core` | `'^(secrets/)*s-router-neon-prod.*\.(env\|ya?ml)$'` — **must precede** the generic `s-router-neon.*` rule |
| `s-router-legacy-prod` | `&s-router-legacy-prod` | `'^(secrets/)*s-router-legacy-prod.*\.(env\|ya?ml)$'` |
| `s-router-neon` / `s-router-neon-new` | `&s-router-neon`, `&s-router-neon-420a96e6` | `'^(secrets/)*s-router-neon.*\.(env\|ya?ml)$'` — catches `s-router-neon-new*` too; this is the rule to split if the two names must diverge |
| `s-router-clab` | `&s-router-clab`, `&s-router-clab-85d85fd9` | `'^(secrets/)*s-router-clab.*\.(env\|ya?ml)$'` |
| `s-router-nixos` / `s-router-test-clients` | `&s-router-nixos`, `&s-router-nixos-live-hat`, `&s-router-nixos-runtime`, `&s-router-nixos-runtime-20c02669` | `'^(secrets/)*s-router-(test\|nixos).*\.(env\|ya?ml)$'` |
| `s-router-vpn-egress` | (no dedicated anchor) | `'^(secrets/)*s-router-vpn-egress.*\.(env\|ya?ml)$'` |
| `s-router-cobalt*` | `&s-router-cobalt`, `&s-router-cobalt-new`, `&s-router-cobalt-new-d95d8ba4`, `&s-router-cobalt-prod` | `'^(secrets/)*s-router-cobalt.*\.(env\|ya?ml)$'`, `'^(secrets/)*s-router-cobalt-wifi\.ya?ml$'`, `'^(secrets/)*s-router-cobalt-vpn-.*'` |

Per-host secret files present in the tree (flat `secrets/`):

- `secrets/s-router-neon-new.yaml`, `secrets/s-router-neon-new-garnet.yaml`,
  `secrets/s-router-neon-new-vm-macs.yaml`,
  `secrets/s-router-neon-nebula-garnet.yaml`,
  `secrets/s-router-neon-prod-vm-macs.yaml`,
  `secrets/s-router-legacy-core.yaml`, `secrets/s-router-legacy-edge.yaml`,
  `secrets/s-router-core.yaml`, `secrets/s-router-clab.yaml`,
  `secrets/s-router-nixos.yaml`, `secrets/s-router-test-clients.yaml`,
  `secrets/s-router-vpn-egress.yaml`, `secrets/s-router-access.yaml`,
  `secrets/s-router-policy-only.yaml`, `secrets/s-router-upstream-selector.yaml`,
  `secrets/s-router-cobalt*.yaml`, `secrets/s-router-cobalt-vpn-*.conf`,
  `secrets/s-lxc-router-root.yaml`, `secrets/s-routers-public-ips.yaml`.
- `secrets/update-sops-keys.sh` and `scripts/check-sops-recipients.sh` reference
  the `s-router-*` names; both are non-protected.

Migration notes:

- A hostname rename changes the `path_regex` match, so every affected file must
  be re-keyed with `sops updatekeys -y <file>` after an operator-approved
  `.sops.yaml` change.
- Never print secret values. Verify with `wc -c` / `sha256sum` only.
- Rotate keys separately per `docs/rekey.md`; do not widen recipients.

## 4. SSH identities in `ssh-keys/manifest.json` and consumers

`ssh-keys/manifest.json` has **no router identity** (only
`l-envil`, `l-esp`, `l-portal`, `s-agents`, `s-sigma`, `s-tau` shapes). Router
SSH access is therefore only via the consumers listed below; renaming a router
host does not rename a manifest identity. The router shapes are trusted
consumers of operator/agent identities through `library/ssh-keys.nix`
(`trustedKeysFor` / `trustedKeysForAll`):

- `library/10-vms/nixos-shell-vm/host-config/ssh.nix` — root + deadbeef get
  `sshKeys.trustedKeysFor "s-agents"`.
- `library/10-vms/nixos-shell-vm/host-config-routers-without-network/ssh.nix` —
  same, for the network-less router shapes.
- `library/ssh-keys.nix` — the `trustedKeysFor` / `trustedKeysForAll` helper
  definitions.
- Direct consumers carrying `s-router-*` host names:
  `nixos/virtual-machine/old/s-router-hetz/machine-base.nix`
  (`trustedKeysForAll [ "s-agents" "l-portal" "l-esp" ]`),
  `nixos/virtual-machine/nixos-anywhere/hetz-test/machine-base.nix` (same),
  `nixos/virtual-machine/nixos-shell-vm/s-test-l-esp/default.nix`,
  `nixos/laptop/l-esp/default.nix`, `nixos/laptop/l-portal/default.nix`,
  `nixos/server/s-gamma/ssh.nix`, `nixos/server/s-delta/ssh.nix`,
  `nixos/server/s-sigma/default.nix`, `nixos/server/s-tau/default.nix`,
  `nixos/server/s-nodus/default.nix`,
  `nixos/server/s-nodus-nixos-hardware/default.nix`,
  `profiles/nixos/ssh/deadbeef-authorized-keys.nix`,
  `profiles/nixos/ssh/s-agents-authorized-keys.nix`.
- `ssh-keys/deadbeef/` has no `*prod*` or `s-router-*` material; the guard
  protects those paths and fails if they appear.

No agent host may be added to any of these lists to get access for a test or
SAT (AGENTS.md).

## 5. VM inventory, persist and manager state, service units

- VM inventory: `nixos/server/nixos-shell-vm-inventory.nix`
  (`instances`, `startOnBootInstances`, `carrierControls.eno1-router-vms`,
  `vhostNics.s-router-nixos`, `qgaSocketFor` names).
- Hypervisor instances: `nixos/server/s-sigma/nixos-shell-servers/default.nix`
  and `nixos/server/s-tau/nixos-shell-servers/default.nix` (both list
  `s-router-neon-prod` in `carrierControls.eno1-router-vms`).
- Persist path: `library/10-vms/nixos-shell-vm/1-helpers/vm-storage-persist.nix`
  mounts `"/persist" = "/persist/vm-persists/${config.networking.hostName}"`,
  so the host-side state directory is derived from `networking.hostName`
  (`/persist/vm-persists/<host>`). Renaming a host changes the directory it
  reads; the operator must move or restore state on the hypervisor in the
  approved window (never `rsync --delete` without capturing the destination).
- Manager state: `services.nixosShellVmManager.persistentDirectory =
  "/persist/vm-persists"` and `instances = lib.listToAttrs (map mkInstance
  keptVms)` in `nixos/server/nixos-shell-vm-inventory.nix`; the manager's
  per-VM records live under that directory.
- Service units: `<vm>-vm.service` (`nixos-shell-vm-manager` per-VM units) for
  each inventory entry; `k3s-vm-auto-rollout.service`/`.timer`; the testing
  lane helper in `profiles/nixos/testing-lane.nix`
  (`testing-lane start|stop|status <vm>`) and `scripts/test-testing-lane.sh`.
- On-boot authority: `s-router-neon-prod` is in `carrierControls` and
  `startOnBootInstances`; `s-router-neon-new` is exempt in
  `alwaysOnTestExemptInstances`.

## 6. Numbered rollback

1. Stop before any edit if permissions are absent: record the blocker and do
   not touch protected files.
2. Snapshot the pre-change tree (`git status --short`, `git diff`, and
   `sha256sum` of every protected file) and the current host generations.
3. Keep the old `.sops.yaml` anchors and `path_regex` rules in place until every
   recipient can decrypt the renamed files.
4. If a rename step fails: restore the old host directory/name and its
   `.sops.yaml` rule, run `sops updatekeys -y` back to the old recipient set,
   then rebuild/roll out the old image (never `nixos-rebuild switch`/`boot`
   inside an agent host).
5. Restore the persist directory from the snapshot taken in step 2 (copy, then
   verify; never `rsync --delete` into a live `/persist/vm-persists`).
6. Re-run the guard and `git status --short`; the tree must be clean and the
   guard must PASS for the change to be considered rolled back.
7. Verify SSH (operator keys), SOPS decryption, and the VM health check before
   declaring the rollback complete; leave the old generation and old keys in
   place during the grace window.

## 7. How to run the guard

```
bash scripts/check-router-host-naming-migration.sh --selftest
bash scripts/check-router-host-naming-migration.sh origin/testing..HEAD
git diff --name-only origin/testing...HEAD
```

`scripts/check-router-host-naming-migration.sh` is fail-closed: it exits
non-zero if any changed path in the range is a protected surface
(`prod-network/prod`, `prod-network/current`, any `nixos/**/s-router-prod*`
or `nixos/**/s-router-legacy-prod*` or `nixos/**/s-router-neon-prod*`, prod
`secrets/*`, `ssh-keys/deadbeef/*prod*`, `prod-network/` outputs) or if
`flake.nix`/`flake.lock` changes a prod input pin. `--selftest` asserts known
protected shapes are flagged and docs/scripts paths are accepted.
`scripts/selftest-router-host-naming-migration.sh` exercises the matcher over
real throwaway git ranges.

## 8. No protected path changed in this issue — confirmation

- Guard: `bash scripts/check-router-host-naming-migration.sh origin/testing..HEAD`
  → `PASS` (see the commit body for exact output).
- `git status --short` → empty (clean tree).
- `git diff --name-only origin/testing...HEAD` → `docs/router-host-naming-migration.md`,
  `scripts/check-router-host-naming-migration.sh`,
  `scripts/selftest-router-host-naming-migration.sh` only.
- `scripts/check-prod-paths.sh` is unchanged and still guards commit and push.

No protected file, secret value, or agent SSH grant was touched or added. The
migration itself is **not** executed here; it waits for explicit, current,
per-session operator permission naming the exact protected files plus a
rebuild window.
