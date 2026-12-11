# VPS bootstrap

How a freshly rented VPS goes from the provider's image + mailed password to
key-only ssh, and what the procedure deliberately leaves to a human. Implemented
by `scripts/bootstrap-vps.sh` (which drives it through the dashboard).

A rented box arrives with a provider image (Debian/Ubuntu) and a mailed root
password that is expired on first use. Two facts about that are worth writing
down, because both mislead:

- **The provider's "installed OS" is the image, not the running system.** A host
  that has been converged to NixOS still shows the original image in the panel
  (s-gamma reports Debian 13 while running NixOS). Any panel action that
  reinstalls or rescue-boots therefore gives you the *provider* image, so
  recovering a NixOS host means: provider image -> `nixos-anywhere` again. The
  panel will never tell you that.
- **Nothing durable should live on the VPS anyway.** The root filesystem is
  `tmpfs` and sops materialises secrets under `/run`; `/persist` is the only
  durable path, and on an ingress-only host it holds no state worth stealing.
  That is what makes a rebuild a ten-minute event rather than a data migration,
  and it is why encryption-at-rest on a box with no TPM is not worth chasing.

## Step 0: key-only ssh

```bash
./scripts/bootstrap-vps.sh <host-or-address>
tmux attach -t vpsbootstrap        # optional, while it runs
```

The script fetches the dashboard with `nix run` (no local checkout) and drives
the whole login in a dashboard-managed pane: it takes the forced password
change, installs `~/.ssh/id_ed25519.pub`, proves that `ssh -o BatchMode=yes`
works, and only then sets `PasswordAuthentication no`. The replacement password
lands in `~/.config/<host>-root-password` (0600); the provider password is read
with `read -s` and handed to the pane through a 0600 temp file, so it is never an
argument, never in shell history and never echoed.

Three details are the whole reason the script exists, and each was learned by
breaking it:

- **The prompt is `New password:`, with no `Current password:` step.** The
  password already authenticated the session, so sshd only asks for the new one.
  A driver waiting for "Current password:" hangs.
- **Answer after the prompt, never up front.** Piping the answers into the pty
  is consumed before the tty turns echo off, so both passwords are written into
  the log. Answering from a real prompt keeps them off the screen.
- **The connection closes once the password changes.** The key install is a
  second login with the new password, and password auth is disabled only after
  `BatchMode` has been proven to work -- otherwise a broken key is a lockout.

## What the script deliberately does not do

- **Nebula identity and the sops recipient.** The host needs
  `nebula-host-crt`/`-key`/`ca-crt` plus its lighthouses' addresses in
  `secrets/<host>.yaml`, and `.sops.yaml` needs an age recipient derived from
  the host's `/persist` SSH host key. Signing that certificate uses the fleet
  CA, so it is a deliberate, supervised step, not a side effect of bootstrap.
- **DNS.** The provider's nameservers stay where they are; only `A`/`AAAA` (and
  never `NS`) move, so a failed experiment is a record flip back.
- **The OS install.** `nixos-anywhere --flake .#<host> root@<address>` wipes the
  box; run it once the host config and its secrets exist.
