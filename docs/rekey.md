# Rolling SSH keys and the cobalt Wi-Fi seed

This repo keeps SSH identity trust and rolling key material in one place:

- `ssh-keys/manifest.json` is the trust manifest. Each identity has an
  `active` generation, an optional `pending` replacement, and an optional
  `previous` grace generation.
- `ssh-keys/deadbeef/<identity>/<key-id>.pub` holds the checked-in public keys.
- `library/ssh-keys.nix` is the only reader. Consumers ask for
  `trustedKeysFor` / `trustedKeysForAll`; there is no date-based glob and no
  "newest file" heuristic.

Do not add a key by dropping a `.pub` file into the tree. Add it through the
manifest (normally `scripts/rekey ssh stage`), because an unreferenced file is
rejected by `scripts/check-ssh-keys.sh` (run in the pre-commit hook).

## SSH rollover

Each host owns its private key; only the `.pub` is committed. The stable role
path (for example `~/.ssh/id_ed25519`) always points at the active key, either
as a regular file that promote migrates into `~/.ssh/keys/<role>/<id>`, or as a
symlink to it. Versioned private keys and their `.pub` live under
`~/.ssh/keys/<role>/<id>`.

```bash
scripts/rekey ssh status [identity]

# 1. Generate a new private key on the owning host, fetch only the .pub,
#    record it as pending, add the new age recipient to .sops.yaml and
#    re-encrypt the secrets via sops updatekeys.
scripts/rekey ssh stage l-esp

# 2. Commit/deploy the expanded trust set (authorized_keys now includes both
#    active and pending), then prove the new key works.
scripts/rekey ssh verify l-esp --target s-gamma --target s-nodus

# 3. Atomically switch the stable path/symlink to the new key.
#    The old active becomes `previous`.
scripts/rekey ssh promote l-esp

# 4. After the grace period, retire the old key: remove its sops recipient,
#    updatekeys, delete its .pub from the manifest, and delete the versioned
#    private key from the host.
scripts/rekey ssh prune l-esp
```

Safety rules enforced by the script:

- Private keys never leave the owning host.
- `stage` refuses to start if a `previous` generation is still present, so at
  most two generations are trusted at once.
- `promote` refuses to run without a recorded successful `verify` (or explicit
  `--force`), and it checks that the stable key on the host still matches the
  manifest's active public key before switching.
- `prune` removes the old `sops` age recipient and runs `updatekeys`; if a key
  was actually compromised, also rotate the SOPS data key with
  `sops rotate --in-place <file>` and rotate the underlying secret values. Git
  history retains old ciphertext encrypted under the old data key.
- `secrets/update-sops-keys.sh` only re-encrypts `secrets/*.yaml` and
  `secrets/*.json.age`. If the rotated identity backs an age anchor that is
  also used by rules outside `secrets/` (for example the protected
  `prod-network/current/secrets/` rule), the script prints a warning; update
  those files explicitly with the required permission before relying on
  revocation.

Identities without `sshTarget`/`keyPath` metadata (for example `admin` or
`l-esp-alt`) need `--ssh-target` and `--key-path` on `stage`/`verify`/`promote`.

`admin` is also the SSH identity of the `s-agents` user and its GitHub
account. After rotating `admin`, add the new public key to GitHub
(`gh ssh-key add ~/.ssh/id_ed25519.pub --title 's-agents rekey ...'`) before
relying on pushes from `s-agents`; the old `previous` key remains valid on
GitHub during the grace period. Do not revert the host symlink to the old key
to work around a missing upload.

SSH host keys (`/persist/etc/ssh/ssh_host_ed25519_key`) and `known_hosts` are a
separate rotation problem and are not handled by this manifest.

## WiFi seed and PSKs

`secrets/s-router-cobalt-wifi.yaml` is the single shared secret read by the APs
(`s-nodus`, `s-ap-nighthawk`, `s-ap-alfa`, `s-router-cobalt-prod`) and clients
(`l-portal`, `l-portal-unstable`, `l-esp`, `l-envil`). The `seed` derives every
plane SSID through `profiles/nixos/network/wifi-ssid-derive.sh`; each plane has
its own `psk` and a cached `ssid` field that must match the derived value.
`wifi check` verifies that every stored `ssid` matches the current seed, and
`wifi rotate` rewrites the `ssid` fields together with the seed.

```bash
scripts/rekey wifi check
scripts/rekey wifi rotate                 # seed + all per-plane PSKs
scripts/rekey wifi rotate --seed-only     # only change derived SSIDs
scripts/rekey wifi rotate --rotate-data-key
```

The rotation decrypts the secret in memory, generates a new seed and PSKs,
validates that all four derived SSIDs are unique and changed, and re-encrypts
the file with `sops encrypt`. Values are never placed in argv or printed.

The current secret schema is single-generation, so a rotation is a coordinated
cutover: deploy the new secret to the APs and clients first, then rebuild/boot
`l-portal` so `/run/l-portal-initrd-wifi.conf` is regenerated from the new
unlock generation. If the initrd cannot associate, the LUKS passphrase or the
`manual-unlock` specialisation is the fallback (or wire LAN / temporarily host a
hotspot to finish a switch). Keep the old values out of commit messages and
logs, and rotate the SOPS data key when a PSK is believed exposed.
