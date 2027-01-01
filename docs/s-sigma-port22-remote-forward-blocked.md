# BLOCKED: s-sigma port 22 -> s-gamma remote forward cannot resolve its target

Task `p0-s-sigma-port22-remote-forward-to-s-gamma` (P000). The exact operator
queue one-liner was executed on this host (the `s-agents` guest on `s-sigma`),
but the SOPS step that derives the s-gamma SSH target fails, so the remote
forward is never created. No forward exists; nothing was left listening on
s-gamma `127.0.0.1:2222`, and none was left on s-sigma (local `2222` absent).

## Observed (non-secret)

Exact queue one-liner, run via `python3 -c` subprocess from
`agent-queue/queue.json`:

    onliner_exit 0 stdout_len 0
    stderr: Failed to get the data key required to decrypt the SOPS file.
            no identity matched any of the recipients

The `sops` call inside it:

    $ sops -d --extract '["meet"]["hostname"]' secrets/s-gamma-runtime.yaml
    exit 128

Same command with the explicit host identities:

    $ SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.txt sops -d --extract '["meet"]["hostname"]' secrets/s-gamma-runtime.yaml
    exit 128 (no identity matched any of the recipients)
    $ SOPS_AGE_SSH_PRIVATE_KEY_FILE=~/.ssh/id_ed25519 sops -d --extract '["meet"]["hostname"]' secrets/s-gamma-runtime.yaml
    exit 128 (no identity matched any of the recipients)

On `s-sigma` itself (`ssh deadbeef@192.168.1.98`, reachable, `sops` present):

    $ cd /persist/home/deadbeef/github/nixos && sops -d --extract '["meet"]["hostname"]' secrets/s-gamma-runtime.yaml
    exit 128
    # also exit 128 with s-sigma's own user identity, its root identity, and
    # /persist/root/.config/sops/age/keys.txt

Shadowed output of the run on `s-sigma`:

    $ cat /tmp/s-sigma-to-s-gamma-portforward.log
    ssh: Could not resolve hostname : Name or service not known

(The stale empty-target pid/log on `s-sigma` is a side effect of the failed
attempt; pid dead, `ss -ltn` on s-sigma has no `:2222`.)

## Root cause

`.sops.yaml` rule for `s-gamma-runtime.(env|ya?ml)` (lines 944-977) lists 15
recipients: `l-portal*`, `l-envil*`, `l-esp*`, `s-gamma*`. It contains no
`s-agents-*` anchor. The identities available on this host derive to
`s-agents-u-73f990a8` (age key file) and `s-agents-u-73f990a8` (ssh-to-age of
`~/.ssh/id_ed25519`), and neither appears in `secrets/s-gamma-runtime.yaml`'s
15 recipient entries. No operator identity exists on this box; the only
sops-nix materialized secrets under `/run/secrets` (on s-agents, s-sigma) do
not include a s-gamma meet hostname; `s-gamma` does not resolve by name from
this host.

## Cannot

The target can only be derived by decrypting `secrets/s-gamma-runtime.yaml`,
and its recipient list excludes every `s-agents` recipient. Adding `s-agents`
to the file's recipients is a SOPS secret edit (prohibited in this segment, and
it requires an existing recipient key that is not available here). Alternative
target discovery is prohibited by the task (must be the resolved s-gamma target,
never s-delta, never a placeholder), and the `ssh -N -R` forward cannot be
started without a resolvable target.

## Operator action

Add the `s-agents` age recipients to the `s-gamma-runtime.(env|ya?ml)` rule in
`.sops.yaml`, run `sops updatekeys -y secrets/s-gamma-runtime.yaml`, then
re-run the task's one-liner on `s-sigma`.
