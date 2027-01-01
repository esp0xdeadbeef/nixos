# Repo hygiene: stale branches, stashes and residual artifacts (P208)

Read-only inventory plus a recorded deployment-approval status. **No branch,
stash, tag or artifact was deleted, pruned, force-updated or rewritten by this
change.** Cleanup happens only after the operator posts per-item approval in
`agent-queue/testing-queue.json` on the `testing` branch (see "Operator
approval record"); the exact commands to execute at that point are prepared
here.

## Why this is a status commit, not a cleanup commit

The task instruction forbids deleting or pruning any branch/stash without
explicit operator instruction naming that exact ref in the job's approval
record. No such approval exists in the queue (`agent-queue/testing-queue.json`
on `testing` does not name any stash or branch to drop; see "Operator approval
record") and the task filesystem has no approval file. Dropping refs on the
strength of a job description would be fabricated approval, so every ref is
preserved and the cleanup is "pending approval".

Nothing here is lost by waiting: the stash commits are regular objects
(`refs/stash` history); dropping a stash only removes the ref.

## Scope and method

Checkouts inspected (live, over SSH or local Nix):

- the job checkout at `/persist/agent-queue/jobs/p2-repo-hygiene-stash-refs-1798779504/repo`
  (and this segment worktree), checked out at `testing` (`1ae72531`);
- the owner's persistent checkout on `s-tau` (`/persist/home/deadbeef/github/nixos`);
- the working checkout on `s-agents` (`/persist/home/deadbeef/github/nixos`);
- the checkout on `s-sigma` (`/persist/home/deadbeef/github/nixos`).

Per candidate: `git branch -vv -a`, `git stash list`, `git for-each-ref`,
`git worktree list`, `git merge-base --is-ancestor <ref> origin/main|origin/testing`,
`git rev-list --count origin/main..<ref>`, `git stash show --name-only`,
per-file `git show origin/main:<file>` versus the stash tree, and a
tracked/untracked sweep for `*.bak` / `*.orig` / `*.rej` / `*.swp`.

## Branches (s-agents checkout; the one with local branches besides `main`)

| Local branch | Tip | Ahead of `origin/main` | In `origin/main` | In `origin/testing` | Remote | Disposition |
|---|---|---|---|---|---|---|
| `agent/p1-cleanup-imperative-ssh-authorized-keys` | `0ac4c2af` | 4 | no | no | `origin/agent/p1-cleanup-imperative-ssh-authorized-keys` at same commit | unique history, filed for merge on its branch — preserve, no deletion proposed |
| `backup/pre-privacy-fix` | `f139baa2` | 8 | no | no | none (local-only) | unique history (k3s/longhorn/etcd series: `27314401`, `e2ffa990`, `370f9ad0`, `38d51562`, `146f0ee1`, `86f63fba`, `2e546242`, `f139baa2`) — preserve |
| `main` | `1a305240` | 0 | yes | no | `origin/main` | not stale |
| `testing` | `551ee85a` | 27 | no | yes (behind `origin/testing` by 6) | `origin/testing` | stale local view, not garbage — no cleanup proposed |

Commands/outputs:

```
$ for b in agent/p1-cleanup-imperative-ssh-authorized-keys backup/pre-privacy-fix testing main; do
    for base in origin/main origin/testing; do git merge-base --is-ancestor "$b" "$base"; echo "$b in $base=$?"; done
    echo "$b ahead-origin/main=$(git rev-list --count origin/main..$b) ahead-origin/testing=$(git rev-list --count origin/testing..$b)"
  done
agent/p1-cleanup-imperative-ssh-authorized-keys in origin/main=1
agent/p1-cleanup-imperative-ssh-authorized-keys in origin/testing=1
agent/p1-cleanup-imperative-ssh-authorized-keys ahead-origin/main=4 ahead-origin/testing=4
backup/pre-privacy-fix in origin/main=1
backup/pre-privacy-fix in origin/testing=1
backup/pre-privacy-fix ahead-origin/main=8 ahead-origin/testing=8
testing in origin/main=1
testing in origin/testing=0
testing ahead-origin/main=27 ahead-origin/testing=0
main in origin/main=0
main in origin/testing=1
main ahead-origin/main=0 ahead-origin/testing=285
```

`origin/main` tip `7740980a` (`2027-01-01 03:23:43`), `origin/testing` tip
`1ae72531` (`2027-01-01 03:20:18`), local `main` `1a305240` = `origin/main` at
the time of the probe.

## Stashes (s-agents checkout; `s-tau` and `s-sigma` have the same class of stashes)

`git stash list` on `s-agents` (7 entries):

```
stash@{0}: On main: preserve local flake.lock before sync                 fbae6057  flake.lock
stash@{1}: On main: preserve-before-push-agents-pycache                  ba1de88a  17 files (AGENTS.md, flake.lock, modules/nixos/python-pycache-prefix.nix, nixos/server/s-nodus/*, prod-network/testing/*, ...)
stash@{2}: On main: flake.lock dirty before pull (eval watcher)           ab488d27  flake.lock
stash@{3}: On main: pre-rebase state                                     9e776f37  .sops.yaml, nixos/server/s-delta/*, s-k3s-tau/{acme-dns,web}.nix
stash@{4}: On main: restart-clean                                        f6ff9959  flake.nix, nixos/server/s-tau/default.nix, overlays/unstable-packages.nix, profiles/default.nix
stash@{5}: On main: pre-push: uncommitted work                           c3e0533d  flake.lock, home-manager/l-envil/home.nix, nixos/laptop/{l-envil,l-esp}/default.nix, s-nodus/mk-sd-image.sh, llm-clients/agents-all.nix
stash@{6}: On feat/s-nodus-efi-boot: pre-rebase stash                   78a438d9  flake.lock
```

Ancestry/containment (`git merge-base --is-ancestor 'stash@{i}' origin/main`
and `origin/testing`): **exit 1 for every stash** (the `refs/stash` commit is a
merge commit that is not reachable from either remote branch). That alone does
not mean the content is unique — see per-file check below.

Per-file check against `origin/main` (`git show <base>:<file>` sha256 vs the
stash tree):

| Stash | Changed files vs its base | Same as `origin/main` | Differs | Note |
|---|---|---|---|---|
| `stash@{0}` | 1 | 0 | 1 | `flake.lock` only; lock delta |
| `stash@{1}` | 17 | 14 | 3 | `AGENTS.md`, `flake.lock`, `nixos/server/s-nodus/default.nix` differ; the 14 others (incl. `prod-network/testing/*`) equal `origin/main` |
| `stash@{2}` | 1 | 0 | 1 | `flake.lock` only |
| `stash@{3}` | 5 | 0 | 5 | `.sops.yaml`, `s-delta/*`, `s-k3s-tau/*` — old pre-rebase state |
| `stash@{4}` | 4 | 0 | 4 | no `prod-network` path |
| `stash@{5}` | 6 | 1 | 5 | |
| `stash@{6}` | 1 | 0 | 1 | `flake.lock` only |

None of the stashes on `s-agents` touches `prod-network/prod/` or
`prod-network/current/`. No stash is the protected prod-network intent stash
(see below). All seven are proposed for eventual drop **only** after operator
approval; the `stash@{1}` unique files and `stash@{3}`/`stash@{4}`/`stash@{5}`
content should be re-inspected before dropping (they look superseded, but that
is a judgement call for the operator).

In `s-tau`'s checkout (`git stash list`, 1 entry):

```
stash@{0}: On main: preserve pre-sync work 1798562452   f263daa4
  files: secrets/s-k3s-sigma-prod.yaml, secrets/s-k3s-tau-prod.yaml
  git diff --stat fa3e7f91 stash@{0} -> 2 files changed, 166 insertions(+), 164 deletions(-)
  sha256 of both files at stash@{0} == main == origin/main (ba4e79e5c8fe / 8c02cc9ab982)
```

So the single `s-tau` stash is **content-identical to `origin/main`** — the
only candidate that is unambiguously safe to drop. It is *not* the
prod-network intent stash either: it touches the SOPS-encrypted
`secrets/s-k3s-*-prod.yaml` files (which are tracked prod secrets, not
`prod-network/prod|current`), and its content is byte-identical to
`origin/main`, so dropping the ref loses nothing.

In `s-sigma`'s checkout (`git stash list`, 6 entries) and its branches:

```
qnap-final            2f38675e  in origin/main=0 (0 commits ahead of origin/main; already contained)
backup/pre-privacy-fix f139baa2  in origin/main=1 (8 ahead)  <- same commit as on s-agents
main                  c12bb8b4  [origin/main: behind 37]
stash@{0} 1c089f7a  flake.lock                      (in origin/main=1)
stash@{1} 0dfcbf6d  agent-queue/queue.json           (in origin/main=1)
stash@{2} d7fb880e  flake.lock                       (in origin/main=1)
stash@{3} 6558afcc  nixos/virtual-machine/nixos-shell-vm/s-k3s-web-image.nix (in origin/main=1)
stash@{4} 65f05fef  secrets/s-k3s-sigma-prod.yaml, secrets/s-k3s-tau-prod.yaml (in origin/main=1)
stash@{5} f80ade13  flake.lock                       (in origin/main=1)
```

All six `s-sigma` stashes are `flake.lock` / `queue.json` / one nix file /
the two `s-k3s-*-prod.yaml` files; the two-file stash@{4} content is the same
class as `s-tau`'s. Not touched; not approved for drop.

### Protected `prod-network` intent stash: pending resolution

Neither checkout has a stash that touches `prod-network/prod/` or
`prod-network/current/`, and none is named as the prod-network intent stash.
The parent task says to preserve "the protected prod-network intent stash until
resolved"; we cannot identify it with certainty from ref names or file paths
(`s-tau` stash@{0} and `s-sigma` stash@{4} touch `secrets/s-k3s-*-prod.yaml`,
which are prod secrets, and their content equals `main`, so they are not a
"unique intent" stash). **Protected intent stash: untouched, unresolved
pending operator naming.** No ref on any host has been dropped.

## Residual artifacts in the tree

- `git ls-files` matching `*.bak` / `*.orig` / `*.rej` / `*.swp`: **none** on
  the job checkout and on `s-tau`/`s-sigma`/`s-agents`.
- No tracked `nix-ssh.bak` in the repository.
- Untracked leftovers on the checkouts (untouched): `docs/network-code-reuse-audit.md`,
  `nixos/virtual-machine/nixos-shell-vm/s-agents/__pycache__/` on `s-agents`;
  large dirty worktrees on `s-tau` (120 entries) and `s-sigma` — pre-existing
  progress, never discarded.

### `s-tau` `nix-ssh.bak` authorized_keys copy

The stale `nix-ssh.bak` copy is a **live host artifact**, not a repository file.
**Live state on `s-tau` this run: absent.** Probed read-only over SSH:

```
$ ssh deadbeef@100.64.0.17 'hostname; ls /etc/ssh/authorized_keys.d/ /persist/etc/ssh/authorized_keys.d/ | tr "\n" " "; echo'
s-tau
/etc/ssh/authorized_keys.d/: deadbeef nix-ssh root  /persist/etc/ssh/authorized_keys.d/: deadbeef nix-ssh root
```

```
$ ssh deadbeef@100.64.0.17 'bash -s' <<'EOF'
find / -xdev -name "*nix-ssh.bak*" 2>/dev/null | head
find /persist -name "*nix-ssh.bak*" 2>/dev/null | head
ls /run/current-system/etc/ssh/authorized_keys.d/
echo gen=$(readlink -f /run/current-system | xargs basename)
EOF
(no find output: no *nix-ssh.bak* path exists on s-tau; rc=0)
deadbeef
deadbeef.gid
deadbeef.mode
deadbeef.uid
nix-ssh
nix-ssh.gid
nix-ssh.mode
nix-ssh.uid
root
root.gid
root.mode
root.uid
gen=g1qsvn9890rlq0bz49jx3gpialgr3g3c-nixos-system-s-tau-26.11.20261230.02a9f7a
```

No `*nix-ssh.bak*` path exists anywhere on `s-tau`'s root or `/persist`
(`find` returned nothing before the `authorized_keys.d` listing; the
`ls` output above is the listing that follows). `s-sigma` also has no
`nix-ssh.bak*` (`ssh deadbeef@100.64.0.16` shows only `deadbeef nix-ssh root`
in both directories).

Historical context: `docs/ssh-authorized-keys-cleanup.md` recorded a stale
`nix-ssh.bak-1791309211` on `s-sigma` and `deadbeef.bak` on `s-nodus` from the
2026-12-29 inventory; both are absent in the current live probes. The
declarative cleanup (`profiles/nixos/ssh/authorized-keys-cleanup.{nix,sh}`,
self-tested by `scripts/test-ssh-authorized-keys-cleanup.sh`) is what removes
`*.bak*` leftovers on the next activation; no manual `authorized_keys` edit was
made by this change.

## Verification (this run) — commands and observed output

Concrete checks against the affected host (`s-tau`) and its NixOS SSH config:

```
$ timeout 120 bash scripts/test-ssh-authorized-keys-cleanup.sh
ssh-authorized-keys-cleanup selftest: ok
(exit 0)
```

```
$ nix eval --json .#nixosConfigurations.s-tau.config.users.users.deadbeef.openssh.authorizedKeys.keys
count= 10
  rekey-s-agents-user-2026-12-21
  deadbeef@admin
  rekey-l-portal-user-2026-12-21
  deadbeef@l-portal
  rekey-l-esp-user-2026-12-21
  deadbeef@l-esp
  rekey-s-sigma-user-2026-12-21
  deadbeef@s-sigma
  rekey-s-sigma-root-2026-12-21
  root@s-sigma
```

```
$ nix eval --json .#nixosConfigurations.s-sigma.config.users.users.deadbeef.openssh.authorizedKeys.keys
count= 10
  rekey-s-agents-user-2026-12-21
  deadbeef@admin
  rekey-l-portal-user-2026-12-21
  deadbeef@l-portal
  rekey-l-esp-user-2026-12-21
  deadbeef@l-esp
  rekey-s-sigma-user-2026-12-21
  deadbeef@s-sigma
  rekey-s-sigma-root-2026-12-21
  root@s-sigma
```

```
$ ssh deadbeef@100.64.0.17 'hostname; ls /etc/ssh/authorized_keys.d/'
s-tau
deadbeef
deadbeef.gid
deadbeef.mode
deadbeef.uid
nix-ssh
nix-ssh.gid
nix-ssh.mode
nix-ssh.uid
root
root.gid
root.mode
root.uid
```

```
$ ssh deadbeef@100.64.0.17 'bash -s' <<'EOF'   # inventory + unique-ref checks (excerpt)
git -C /persist/home/deadbeef/github/nixos branch -vv
git -C /persist/home/deadbeef/github/nixos stash list
git -C /persist/home/deadbeef/github/nixos for-each-ref
git -C /persist/home/deadbeef/github/nixos merge-base --is-ancestor 'stash@{0}' origin/main; echo $?   # 1
git -C /persist/home/deadbeef/github/nixos show 'stash@{0}:secrets/s-k3s-sigma-prod.yaml' | sha256sum
git -C /persist/home/deadbeef/github/nixos show 'main:secrets/s-k3s-sigma-prod.yaml' | sha256sum
EOF
  backup/pre-privacy-fix f139baa2 fix(k3s): provide Longhorn host tools and etcd snapshots
* main                   b74acd3f [origin/main: behind 238] fix(secrets): strip separator backslashes from website domain list
stash@{0}: On main: preserve pre-sync work 1798562452
f139baa2cd08f2f21b036032b14bf72e96b9a25f commit  refs/heads/backup/pre-privacy-fix
...
ba4e79e5c8feb80d4d495dcf63864da3012cc8ecc253f5186726ac377d8aedbb  -   (stash)
ba4e79e5c8feb80d4d495dcf63864da3012cc8ecc253f5186726ac377d8aedbb  -   (main)
```

```
$ ssh deadbeef@100.64.0.19 'bash -s' <<'EOF'   # s-agents checkout inventory
git -C /persist/home/deadbeef/github/nixos branch -vv
git -C /persist/home/deadbeef/github/nixos stash list
git -C /persist/home/deadbeef/github/nixos for-each-ref
EOF
  agent/p1-cleanup-imperative-ssh-authorized-keys 0ac4c2af [origin/agent/p1-cleanup-imperative-ssh-authorized-keys] docs(ssh): record live authorized_keys cleanup rollout and remaining gaps
  backup/pre-privacy-fix                          f139baa2 fix(k3s): provide Longhorn host tools and etcd snapshots
* main                                            1a305240 [origin/main] BLOCKED - s-sigma rebuild+reboot cannot be performed: no path to authenticate to s-sigma
  testing                                         551ee85a [origin/testing: behind 6] chore(agent-queue): requeue testing tasks with concrete infra test gates
stash@{0}: On main: preserve local flake.lock before sync
...
stash@{6}: On feat/s-nodus-efi-boot: pre-rebase stash
```

## Operator approval record

| Item (exact ref/artifact) | Proposed action | Approval text | Timestamp | Command run |
|---|---|---|---|---|
| `stash@{0}` (s-tau, `f263daa4`, content == `main`) | `git stash drop 'stash@{0}'` | **pending — not approved** | — | — |
| `stash@{0}`..`stash@{6}` (s-agents) | `git stash drop` per named ref | **pending — not approved** | — | — |
| `stash@{0}`..`stash@{5}` (s-sigma) | `git stash drop` per named ref | **pending — not approved** | — | — |
| `backup/pre-privacy-fix` (s-agents, s-sigma) | `git branch -D` after merge/preserve decision | **pending — not approved** | — | — |
| `agent/p1-cleanup-imperative-ssh-authorized-keys` | none (remote branch, merge path) | n/a | — | — |
| `testing` local branch behind `origin/testing` | `git branch -f testing origin/testing` | **pending — not approved** | — | — |
| protected `prod-network` intent stash | keep untouched until operator names it | **pending identification** | — | — |

No row is approved because no explicit per-item operator instruction naming a
branch or stash has been recorded for this task. `agent-queue/testing-queue.json`
on `testing` (`73e28ce9`) lists 11 P211–P221 tasks and does not mention this
task or name any ref. Per the task rule, no branch or stash is deleted until
such approval exists; the references stay untouched for the operator to
decide. The prepared commands are exactly the "Command run" entries above and
are not executed in this change.

## Approval procedure for the operator

1. Edit `agent-queue/testing-queue.json` on `testing` (reviewed PR/forge
   change) and add an approval record naming each exact ref, e.g.:

   ```json
   "hygiene_approval": {
     "task": "p2-repo-hygiene-stash-refs",
     "approved_refs": ["stash@{0} (s-tau f263daa4)", "..."],
     "approved_by": "<operator>",
     "approved_at": "<ISO-8601>"
   }
   ```

   or reply in the task thread with `approve drop <host>:<exact ref>` lines.
2. Only then run the per-ref drop commands on the named host, verify with
   `git stash list` / `git branch -vv`, and record the output in this table.
3. Until step 1 happens, the operator-approved cleanup stays **pending**
   (every ref above is still present) and the `s-tau` `nix-ssh.bak` state is
   the live-evidence result recorded above (absent; nothing to delete).
