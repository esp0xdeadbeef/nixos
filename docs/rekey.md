# Rolling SSH keys and the cobalt Wi-Fi seed

This repo keeps SSH identity trust and rolling key material in one place:

- `ssh-keys/manifest.json` is the trust manifest. Each identity has an
  `active` generation, an optional `pending` replacement, and an optional
  `previous` grace generation. Hosts whose user key must authenticate to
  GitHub over SSH set `githubAccount` (the account login).
- `ssh-keys/deadbeef/<identity>/<key-id>.pub` holds the checked-in public keys.
- `library/ssh-keys.nix` is the only reader. Consumers ask for
  `trustedKeysFor` / `trustedKeysForAll`; there is no date-based glob and no
  "newest file" heuristic.

Do not add a key by dropping a `.pub` file into the tree. Add it through the
manifest (normally `scripts/rekey ssh stage`), because an unreferenced file is
rejected by `scripts/check-ssh-keys.sh` (run in the pre-commit hook).

## SSH rollover

Each host owns its private key; only the `.pub` is committed. The stable role
path (e.g. `~/.ssh/id_ed25519`) always points at the active key, either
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
- `secrets/update-sops-keys.sh` re-encrypts `secrets/*.yaml`,
  `secrets/*.json.age`, and the non-protected
  `prod-network/testing/secrets/{runtime.yaml,vlan*.json.age,devices/*.sops.yaml}`
  files (the `s-router-neon-new` / `s-router-cobalt-new` boot secrets). If the
  rotated identity backs an age anchor that is also used by rules outside
  those paths (e.g. the protected `prod-network/prod/` or
  `prod-network/current/secrets/` rules), the script prints a warning; update
  those files explicitly with the required permission before relying on
  revocation.

Identities without `sshTarget`/`keyPath` metadata (e.g. `s-agents` or
`l-esp-alt`) need `--ssh-target` and `--key-path` on `stage`/`verify`/`promote`.

For identities with `githubAccount`, `stage` adds the pending public key to
that GitHub account with `gh ssh-key add` and `prune` removes the previous
public key with `gh ssh-key delete` (matched by key material, not title). This
replaces the old manual upload step for hosts that push over SSH. Run the
script from a host where `gh auth login` is authenticated as that account with
the `admin:public_key` scope; the stored `gh auth login` session is preferred
over an exported `GH_TOKEN`, which is often a repo-scoped token without key
management permission. The old `previous` key remains valid on GitHub during
the grace period and is removed only by `prune`.

SSH host keys (`/persist/etc/ssh/ssh_host_ed25519_key`) and `known_hosts` are a
separate rotation problem and are not handled by this manifest.

## WiFi seed and PSKs

`secrets/s-router-cobalt-wifi.yaml` is the shared secret read by the APs
(`s-nodus`, `s-ap-nighthawk`, `s-router-cobalt-prod`) and clients
(`l-portal`, `l-portal-unstable`, `l-esp`, `l-envil`). It holds two generations:

```yaml
generations:
  SEED:                     # active generation
    seed: ...
    cobalt-clients: { psk: ..., ssid: ... }
    cobalt-clients-vpn: { psk: ..., ssid: ... }
    cobalt-mgmt: { psk: ..., ssid: ... }
    cobalt-unlock: { psk: ..., ssid: ... }
  OLD-SEED:                 # previous generation, present during rollover
    seed: ...
    cobalt-clients: { psk: ..., ssid: ... }
    ...
```

The `seed` derives every plane SSID at runtime through
`profiles/nixos/network/wifi-ssid-derive.sh`. The cached `ssid` field is never
used to configure a network; it exists so `wifi check` can validate derivation
and so a human can read the current network names without running the script.
`wifi check` validates both generations: stored `ssid` matches derivation, SSIDs
are unique within a generation, and OLD-SEED SSIDs differ from SEED.

```bash
scripts/rekey wifi check
scripts/rekey wifi rotate                 # new seed + PSKs; SEED becomes OLD-SEED
scripts/rekey wifi rotate --seed-only     # change only the seed, keep PSKs
scripts/rekey wifi rotate --rotate-data-key
```

`wifi rotate` preserves the old active generation under `OLD-SEED` (seed, PSKs
and cached SSIDs) and writes the new material under `SEED`. Rotating again
replaces `OLD-SEED`; finish the previous migration before rotating twice.

Rollover without a LAN cable:

- Clients keep both SEED and OLD-SEED profiles (SEED higher priority), so they
  can join un-updated APs and updated APs during the rollout.
- `s-nodus` advertises the OLD-SEED `cobalt-clients` BSS on 2.4 GHz while
  OLD-SEED exists. A guard stops it after 24 hours with new-generation clients
  connected and zero old-generation clients; it restarts it if the new
  generation has no clients.
- Deploy the new secret to clients and APs in any order. l-portal initrd Wi-Fi
  uses only SEED, so if it cannot associate, unlock with the LUKS passphrase or
  the `manual-unlock` specialisation.
- Remove `OLD-SEED` when the rollout is done to retire the old profiles/BSS.

Keep old values out of commit messages and logs, and rotate the SOPS data key
when a PSK is believed exposed.

## Internal Git service PSK

`secrets/agent-git.yaml` holds the P0 agent worker's internal Git endpoint and
PSK with an old/new grace generation:

```yaml
endpoint: ...          # service URL; populated from SOPS, never hardcoded
psk: ...               # active PSK/token
previous_psk: ...      # previous generation during grace (may be empty)
```

The file's `.sops.yaml` rule is restricted to the `s-agents` age recipients.
Operators set `endpoint` with `sops edit secrets/agent-git.yaml`. While it is
unset the worker falls back to GitHub using `gh-token`, so P0 tasks keep
running; endpoint errors are retried and never self-pause the queue.

```bash
scripts/rekey agent-git status
scripts/rekey agent-git check
scripts/rekey agent-git rotate --dry-run
scripts/rekey agent-git rotate
scripts/rekey agent-git rotate --rotate-data-key
```

`rotate` moves the active `psk` to `previous_psk` (old/new grace), generates a
new active `psk`, re-encrypts the secret, and runs `sops updatekeys -y
secrets/agent-git.yaml`. The worker tries the active PSK and falls back to
`previous_psk` on authentication failure during the grace period. Rotate again
to drop the older generation once the service and clients have moved over.
Keep old values out of commit messages and logs.

## Email account secret rotation and WiFi re-enrollment notification

`scripts/rekey email` rotates `MAIL_ACCOUNT_PASSWORD` in the existing SOPS
mail account env files without printing plaintext:

```bash
scripts/rekey email status
scripts/rekey email check
scripts/rekey email rotate --dry-run
scripts/rekey email rotate                 # all secrets/mail-account-*.yaml
scripts/rekey email rotate --account 001   # one account file
```

The rotation is atomic across the selected files: all new ciphertexts are
encrypted before any file is replaced, so a failure leaves the SOPS files
unchanged and sends no notification. `status`, `check` and `--dry-run` never
mutate secrets and never send mail. After a successful rotation, exactly one
notification is sent through the existing `secret-alert-mail` SOPS SMTP path
to the recipient resolved from `secrets/rotation-notify.yaml`
(`rotation/notify/email`), containing the current WiFi SSIDs/passwords from
`secrets/s-router-cobalt-wifi.yaml` SEED generation and a portal enrollment
link built from `rotation/notify/portal-domain`. No recipient, portal domain,
SSID, PSK or password is printed to stdout/stderr or written to audit records;
the audit records only carry recipient roles and outcomes.

Operator-only secret step: set the real notification address and portal domain
through SOPS, never in a file or argument:

```bash
sops edit secrets/rotation-notify.yaml
# set rotation/notify/email to the operator's personal address
# set rotation/notify/portal-domain to the portal hostname (no scheme/path)
```

The portal (`profiles.nixos.web.portal`) serves the authenticated alias mapping
(`access-client`/plane -> SSID, PSK and enrollment instructions) using one-time
scoped invite links and server-side sessions from the contact-intake model.
Create an invite with `wifi-portal invite --role family --site cobalt` on the
enabled portal host. The portal reads the SOPS WiFi secret and portal domain at
runtime; PSKs/SSIDs are never stored in the Nix store, unauthenticated pages,
logs, audit records or tests.
