# network-* code reuse / Ponytail audit (P1)

Task: `p1-network-code-reuse-ponytail-audit` (P100 preprod, routed to the
`preprod/p1-network-code-reuse-ponytail-audit` branch in `nixos` and in each of
the 14 `network-*` repositories; never `main`).

Shared home for non-layer-owned test/plumbing helpers (FS-166, FS-981):
`network-labs/shared/` (already a sibling checkout and flake input of every
layer repo).

- `network-labs/shared/run-all-tests.sh` — canonical contract test runner
  (discovers `network-*/tests`, `cd`s into each repo, propagates failures).
  Every repo's `run-all-tests.sh` is a thin exec shim
  (`network-labs/shared/run-all-tests-shim.sh`).
- `network-labs/shared/pre-commit-nix-parse.sh` — canonical
  `.githooks/pre-commit` (parse-only, never rewrites formatting).
- `network-labs/shared/python/network_plumbing.py` — generic dict/list/string
  coercers and POSIX shell quoting for Python renderer/tool scripts.
- `network-labs/shared/flake-fragment.nix` — shared systems list,
  `forAllSystems` helper and `mkTestShell` devShell boilerplate.
- `network-labs/shared/selftest.sh` + `python/test_network_plumbing.py` —
  hermetic checks for the shared helpers.
- `network-labs/shared/check-reuse.sh` — structural dedup guard run from the
  workspace root.
- `network-compiler/lib/controlled-skip.nix` — the single owner implementation
  of the implementation-layer controlled-skip contract; `network-control-plane-model`
  and `network-forwarding-model` import it through the flake input chain and
  no longer carry a copy.
- `network-labs/tests/lib/model-fixture.sh` — shared real-bundle fixture helper.

Nothing network-semantic (routes, routing style, loopbacks, NAT/NAT66, DNS
policy, firewall allows, prefixes) moved between layers. Only test, build and
plumbing code moved to the shared home (FS-171, FS-173, FS-090).

## Per-repo audit table

| Repo | Duplicates / custom helpers found | Shared helper chosen / action |
| --- | --- | --- |
| network-codex-agent | 16-line own `run-all-tests.sh`; no Ponytail section in AGENTS.md | runner → shared shim; AGENTS.md Ponytail section added. |
| network-compiler | byte-identical 16-line runner (13 repos); parse-only `.githooks/pre-commit` copy; `devShells` block; no Ponytail section | runner → shim; hook → shared; `devShells` → `flake-fragment.mkTestShell`; AGENTS.md section. Keeps the single canonical `lib/controlled-skip.nix`. |
| network-control-plane-model | duplicate `lib/controlled-skip.nix`; duplicated runner/hook/devShells; no Ponytail section | deleted `lib/controlled-skip.nix`, imports `network-compiler/lib/controlled-skip.nix` via the flake input chain; runner → shim; hook → shared; devShells → shared; AGENTS.md section. |
| network-forwarding-model | duplicate `lib/controlled-skip.nix`; second `implementation/` tree duplicating `lib/` and `s88/`; duplicated runner/hook/devShells; no Ponytail section | deleted `implementation/` and moved real files over the wrappers at repo root (`lib/`, `s88/`, `compiler-input/`); deleted `lib/controlled-skip.nix` and imports the canonical one; runner → shim; hook → shared; devShells → shared; AGENTS.md section. |
| network-labs | duplicated runner/hook/devShells; no Ponytail section | owns `shared/` (runner, shim, hook, `python/network_plumbing.py`, `flake-fragment.nix`, selftest, check-reuse); runner → shim inside `shared/`; hook → shared; devShells → `flake-fragment`; AGENTS.md section. |
| network-realization-model | duplicated runner/hook/devShells; AGENTS.md | runner → shim; hook → shared; devShells → shared; AGENTS.md section. |
| network-realization-schema | duplicated runner/hook/devShells; AGENTS.md | runner → shim; hook → shared; devShells → shared; AGENTS.md section. |
| network-renderer-access-endpoint-nixos | duplicated runner/hook/devShells; AGENTS.md | runner → shim; hook → shared; devShells → shared; AGENTS.md section. |
| network-renderer-containerlab-linux-backend | duplicated runner/hook/devShells; Python helper reimplementations (`_dict`, `_dict_value`, `_string_value`, `_string_list`, `_dict_list`, `_sh` …); duplicated s88 `solver_input` vs `site_validation` helpers; AGENTS.md | `clabgen/plumbing.py` (the temporary in-repo copy) removed; `clabgen/__init__.py` puts `network-labs/shared/python` on `sys.path` and modules import `network_plumbing`; `solver_input.py` imports validation from `site_validation.py`; runner → shim; hook → shared; devShells → shared; AGENTS.md section. |
| network-renderer-nebula | duplicated runner/hook/devShells; AGENTS.md | runner → shim; hook → shared; devShells → shared; AGENTS.md section. |
| network-renderer-nixos | duplicated runner/hook/devShells; AGENTS.md | runner → shim; hook → shared; devShells → shared; AGENTS.md section. |
| network-renderer-openconfig | duplicated runner/hook/devShells; AGENTS.md; test resolved sibling `network-labs` from a hardcoded path | runner → shim; hook → shared; devShells → shared; contract test resolves the workspace sibling; AGENTS.md section. |
| network-renderer-wireguard | duplicated runner/hook/devShells; no `network-labs` flake input (needed for the shared devShell); AGENTS.md | added `network-labs` input and `flake-fragment` devShell; runner → shim; hook → shared; AGENTS.md section. |
| network-site-esp | own runner shim; stale AGENTS.md shared-home pointer; Python `scripts/_shquote.py` reimplementation of `shquote`; hardcoded host path in SAT tooling | AGENTS.md pointer updated to `network-labs/shared/`; `_shquote` helpers import `network_plumbing`; added tests for the shared helpers; runner → shim; AGENTS.md section. |

## Cross-repo dedup result

- `run-all-tests.sh`: 13 byte-identical copies replaced by one-line shims that
  exec `network-labs/shared/run-all-tests.sh --repo-dir <repo>`.
- `.githooks/pre-commit`: 4 per-repo copies replaced by shims that exec
  `network-labs/shared/pre-commit-nix-parse.sh`.
- `controlled-skip.nix`: one owner copy (`network-compiler/lib/controlled-skip.nix`);
  duplicates in `network-control-plane-model` and `network-forwarding-model`
  deleted.
- `network-forwarding-model/implementation/`: deleted (second `lib/` + `s88/`
  tree duplicating root-level `lib/` and `s88/`).
- Python plumbing: shared `network_plumbing.py` replaces per-module `_dict`,
  `_string_list`, `_string_value`, `shquote`, `_sh` reimplementations.
- Flake boilerplate: `flake-fragment.nix` replaces per-repo `systems`,
  `forAllSystems`/`mkTestShell` blocks.
- AGENTS.md: all 14 `network-*` repositories document the shared home and the
  Ponytail/code-reuse discipline.

## Verification (re-run on the task-branch workspace)

Workspace: fresh clones of each repo's `preprod/p1-network-code-reuse-ponytail-audit`
branch, with a `nixos` worktree checkout as sibling.

- `bash network-labs/shared/selftest.sh` → `PASS: network_plumbing helpers` /
  `PASS network shared selftest` (rc=0).
- `bash network-labs/shared/check-reuse.sh <workspace>` → `PASS network code
  reuse (shared runner/hook/python/flake-fragment, one controlled-skip,
  pinned inputs)` (rc=0).
- `bash network-labs/shared/run-all-tests.sh` → all 14 suites PASS: compiler,
  cpm, forwarding, lab, realization, schema, access-endpoint, clab, nebula,
  nixos (bridge/DNS/firewall/ECMP-BFD/policy-carrier/provider-DNS/render/
  cache/reservation), openconfig, wireguard, codex-agent FS contract/hygiene,
  site-esp (6 python suites, 76 tests).
- `nix flake check --no-build --no-write-lock-file --override-input <network-*>
  git+file://<workspace>/<repo>` for all 12 flake repos → `all checks passed!`
  (rc=0 each).
- Targeted NixOS eval on the affected host with the 12 network-* inputs
  overridden to the task-branch workspace:
  `nix eval .#nixosConfigurations.s-router-neon-new.config.networking.hostName`
  → `s-router-neon-new`; `systemd.network.networks` count → `202`;
  `system.build.toplevel.drvPath` →
  `/nix/store/zq67ifvzlh0dh2bxc4b3zay7cwk8xrxn-nixos-system-s-router-neon-new-26.11.20261228.c0e0185.drv`.
- Dedup spot checks in the workspace: one `lib/controlled-skip.nix`
  (`network-compiler/lib`), all `run-all-tests.sh` are shims, all 4
  `.githooks/pre-commit` files are the same shim, `network-forwarding-model/implementation`
  absent, `network-labs/shared/python/network_plumbing.py` present.
- No protected `prod-network/prod`, `prod-network/current`, `*-prod` /
  `*-legacy-prod` path, secret or SSH key was touched.
