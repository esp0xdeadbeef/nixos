# s-sigma:22 remote forward on s-gamma (P000 record)

Task: `p0-s-sigma-port22-remote-forward-s-gamma-v3`. Run on `s-agents`.

## Command (exact operator one-liner, run verbatim in the repo worktree)

```sh
export SOPS_AGE_KEY_FILE="$HOME/.config/sops/age/keys.txt"; SG="$(sops -d --extract '["meet"]["hostname"]' secrets/s-gamma-runtime.yaml | tr -d '\r\n' | sed 's/^meet\.//')"; test -n "$SG" || { echo empty-sops-target >&2; exit 1; }; nohup ssh -i "$HOME/.ssh/id_ed25519" -o IdentitiesOnly=yes -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=accept-new -R 127.0.0.1:2222:192.168.1.98:22 "root@$SG" >/tmp/s-sigma-to-s-gamma-portforward.log 2>&1 & echo $! >/tmp/s-sigma-to-s-gamma-portforward.pid
```

## Observed non-secret results

- `cat /tmp/s-sigma-to-s-gamma-portforward.pid` -> `1243515`; process `ssh` alive (verified after disconnect).
- Files exist: `/tmp/s-sigma-to-s-gamma-portforward.log` (0 bytes) and `.pid`.
- s-gamma `ss -ltn` contains: `LISTEN 0 128 127.0.0.1:2222 0.0.0.0:*`.
- SSH banner through 127.0.0.1:2222: `ssh-keyscan -p 2222 127.0.0.1` returned `# 127.0.0.1:2222 SSH` and 3 key lines (s-sigma sshd).
- s-sigma port 22 untouched: s-gamma `ss -ltn` still shows `:22` listeners (pre-existing).
- No local 2222 listener created on s-sigma; no s-delta target used; s-sigma sshd untouched.
- SOPS target resolved at runtime from `meet.hostname` only; no domain/IP/SOPS value is recorded here.
