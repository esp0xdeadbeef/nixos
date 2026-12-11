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

# Installing when kexec cannot fit

`nixos-anywhere` normally kexecs a NixOS installer. That image's initrd is a
single **423 MB contiguous** segment, and a 1 GiB cloud VM cannot place it: the
running kernel ends at ~0x1d4d89bf, RAM tops out near 951 MiB, and once the
provider image's userspace is up the buddy allocator's largest block is order 10
(~4 MiB). The load syscall then fails with `Invalid argument`, and
`kexec_file_load` is not available on these kernels at all.

What does work on such a box (verified on `s-delta`, 1 vCPU / 1 GB / 20 GB):

1. **Boot the provider rescue system** (Hetzner: Rescue → "Enable rescue &
   power cycle", with the operator key selected). It runs from RAM, so the
   target disk is unused and `/dev/sda` is free.
2. **Install Nix in the rescue system**: `apt-get install -y nix-bin`.
3. **Run only the disko phase**, so the layout comes from the flake and not from
   hand-written `parted`:
   ```
   nixos-anywhere --flake path:/home/deadbeef/github/nixos#s-delta \
     --phases disko root@<ip>
   ```
4. **Move the store onto the disk it just made.** The rescue root is a ~476 MB
   overlay; anything nix writes to `/nix` there fills it (`No space left on
   device` copying even `disko`). After disko has mounted the new layout at
   `/mnt`:
   ```
   mount --bind /mnt/nix /nix        # store now has the full disk
   mkdir -p /mnt/tmp && chmod 1777 /mnt/tmp
   echo TMPDIR=/mnt/tmp >> /etc/environment   # keep temp off the overlay
   ```
5. **Install** (the Debian `nix` has no `nixos-install`; take it from nixpkgs):
   ```
   nix shell nixpkgs#nixos-install-tools -c nixos-install \
     --no-root-passwd --root /mnt --system <toplevel-from-the-flake>
   ```
6. **Reboot.** GRUB is installed on `/dev/sda` by `nixos-install`, and the rescue
   system is one-shot: the next boot is the installed NixOS.

Notes that cost real time, worth not rediscovering:

- `nixos-anywhere` copies the closure to the target's `/nix`. Without step 4 that
  is RAM, and it fails part-way through with `No space left on device` — the log
  looks like a network problem and is not one.
- The stock kexec `run` script injects the installer's keys by appending a cpio
  with `ssh/authorized_keys` taken from the host's `/root/.ssh`. A hand-rolled
  kexec that skips that step gives a booted installer that answers `Permission
  denied (publickey)` — put the key in `/root/.ssh/authorized_keys` *before*
  kexecing.
- `hcloud`/console rescue: the rescue root password only appears in the console
  HTML while the enable dialog is up; the SSH key selected in that dialog is the
  thing to rely on.
