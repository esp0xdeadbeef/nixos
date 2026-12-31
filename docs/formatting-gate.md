# Formatting gate

`nixpkgs-fmt` is the one formatter for this repo. The gate makes formatting
drift fail at `nix flake check` and at `nix fmt -- --check`; it never rewrites
files on the check path, and no other file is reformatted by it.

## Owner decision: `checks.<system>.formatting` in flake.nix

**May flake.nix gain a `checks.<system>.formatting` output? Yes — one small
`checks` attribute is allowed.**

AGENTS.md asks that `flake.nix` stay as small as possible and that new things
come from `default.nix`. The formatting gate needs to be reachable from
`nix flake check`, and `nix flake check` only runs `checks.<system>.<name>`
outputs declared by the flake — there is no way to attach a flake check from
outside flake.nix. The owner therefore permits the minimal output:

```nix
checks = forAllSystems (system: import ./default.nix {
  pkgs = nixpkgs.legacyPackages.${system};
  src = ./.;
});
```

The check derivation itself lives in root `default.nix`, not in flake.nix, so
flake.nix only gains the wiring above. Previously the repo had no root
`default.nix`; this one holds the flake-level checks only (not a host config).

The owner rule that blocked the earlier `chore(fmt)` commit (formatting flake.nix
is allowed but flake.nix edits for anything else stay small) is unchanged: the
gate adds seven lines and no other flake-level concern.

## What the gate does

- `checks.<system>.formatting` (root `default.nix`) runs
  `nixpkgs-fmt --check ${src}` over the flake source tree and fails with
  `error: fail on changes` and `N / M would have been reformatted` when any
  tracked `.nix` file drifts. It is a read-only check: nothing is rewritten.
- `nix fmt -- --check [files]` reaches the same result through the existing
  `fmt-nix-only` formatter wrapper. The wrapper now forwards `--check` /
  `--explain` to `nixpkgs-fmt` instead of silently dropping them; previously
  `nix fmt -- --check <file>` rewrote the file and exited 0.
  `--check` with no file args checks the whole tree (same scope as bare `nix
  fmt`).
- The pre-commit hook and `.github/workflows/nix-check.yml` already run
  `nixpkgs-fmt --check` over the changed `.nix` files; this gate is the
  tree-level/`nix flake check` equivalent, not a second CI system.

## Verification

- Misformatted probe file (staged as untracked in the flake source) fails:

  ```
  $ printf '{a=1;}\n' > drift-probe.nix && git add -N drift-probe.nix
  $ nix build .#checks.x86_64-linux.formatting
  > .../drift-probe.nix
  > 1 / 651 would have been reformatted
  > error: fail on changes
  ```

  Diff of the drift vs `nixpkgs-fmt`:

  ```diff
  -{a=1;}
  +{ a = 1; }
  ```

- `nix fmt -- --check drift-probe.nix` fails the same way and leaves the file
  unchanged (`exit=1`).
- On the formatted tree both pass: `nix build .#checks.x86_64-linux.formatting`
  exits 0, and `nix fmt -- --check` reports `0 / 650 would have been
  reformatted`.
- `nix flake check --no-write-lock-file --all-systems`:

  ```
  checking derivation checks.aarch64-linux.formatting...
  derivation evaluated to ...-formatting-check.drv
  checking derivation checks.i686-linux.formatting...
  checking derivation checks.x86_64-linux.formatting...
  checking derivation checks.aarch64-darwin.formatting...
  ...
  running 0 flake checks...
  all checks passed!
  ```

  (`--all-systems` evaluates the other systems' checks; only the native
  x86_64-linux check is built on an x86_64 host, so the `--all-systems` run is
  an evaluation gate plus the native check. `nix flake check --no-write-lock-file
  --all-systems --no-build` also ends with `all checks passed!`.)

Notes: pass `--no-write-lock-file` on a checkout whose committed `flake.lock`
is stale relative to `flake.nix` (it is on the `testing` branch at the time of
writing), so evaluation does not rewrite the lock in place.
