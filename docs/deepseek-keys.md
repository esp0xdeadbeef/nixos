# DeepSeek API keys: per-context routing and staged rollover

The platform has no public API-key management endpoint, so key creation/deletion
uses the logged-in web session of `platform.deepseek.com` from a browser over
CDP. There is no full key backup on the platform: a key is shown in full only
when it is created. The script therefore writes the key straight from the
browser session into SOPS through stdin; it never prints the key, puts it in
argv, or stores it in a file outside SOPS.

## Contexts and separate SOPS files

`deepseek-keys/manifest.json` is the single source of truth (the same
active/previous generation model as `ssh-keys/manifest.json`). Each context has
its own platform key name, its own SOPS file and its own secret key:

| box | platform key | SOPS file | secret key | consumers |
| --- | --- | --- | --- | --- |
| `l-esp` | `l-esp` | `secrets/deepseek-l-esp.yaml` | `deepseek-api` | NixOS + HM on l-esp (pi, claude wrapper, system) |
| `l-envil` | `l-envil` | `secrets/deepseek-l-envil.yaml` | `deepseek-api` | NixOS + HM on l-envil |
| `s-agents` | `s-agents` | `secrets/deepseek-s-agents.yaml` | `deepseek-api` | NixOS + HM on s-agents (pi, claude wrapper, router) |

There is one key per box, not per consumer. Installing `pi` itself is generic
and does not require a DeepSeek key: the machine loader renders `models.json`
from whatever provider contributions exist. A host gets a DeepSeek key only
when it imports the optional provider profiles (NixOS `claude-deepseek` and/or
HM `deepseek`/`claude-code`, currently l-esp, l-envil, s-agents); those
profiles install `sops.secrets."deepseek-api"` from
`secrets/deepseek-${hostname}.yaml` and contribute the DeepSeek/XField model
provider setup. `l-portal` has no DeepSeek provider profile and no DeepSeek
key.

Every `secrets/deepseek-*.yaml` is its own SOPS file with its own creation rule
in `.sops.yaml`: the box that consumes the key plus the operator l-esp keys (so
the rotation script can re-encrypt it). A compromised box therefore cannot
decrypt another box's key.

Add another box/consumer with:

```bash
scripts/deepseek-keys.mjs add-context s-nodus \
  --key-name s-nodus \
  --sops-file secrets/deepseek-s-nodus.yaml \
  --sops-key deepseek-api
```

(also add a matching `.sops.yaml` creation rule for the new file; the provider
profile picks it up automatically when imported on that host).

## Authentication

Run the script on l-esp. It reuses a running Chrome CDP endpoint on
`127.0.0.1:9222` (the agent browser is usually already logged in), or starts a
persistent-profile Chrome (`~/.config/deepseek-keys-chrome`) on the same port.
If the platform asks for a login, the script says so and waits while you log in
in the browser window. No token or password is copied out of the browser: API
calls run inside the page with the logged-in session.

## Commands

```bash
# inspect manifest vs platform keys (read-only)
scripts/deepseek-keys.mjs status

# per-context spend/tokens for the last 30 days (read-only)
scripts/deepseek-keys.mjs usage --days 30
scripts/deepseek-keys.mjs usage --days 30 --context s-agents-router

# first rollout: create missing keys and write them to each context's SOPS file
scripts/deepseek-keys.mjs rollout

# rollover: create new keys for every context, move current keys to previous
scripts/deepseek-keys.mjs rotate

# after the hosts are deployed (default is dry-run; --yes actually deletes)
scripts/deepseek-keys.mjs prune --grace-days 7
scripts/deepseek-keys.mjs prune --grace-days 7 --yes
```

`rollout` is idempotent: contexts that already have an active key and SOPS file
are skipped; `rotate` (or `rollout --force`) replaces them. Old keys remain
valid on the platform as `previous` until `prune --yes` deletes them, so hosts
can be deployed in any order. Unmanaged platform keys (not in the manifest) are
never deleted automatically.

## Rollover discipline

The sequence mirrors `scripts/rekey ssh`:

1. `rotate` creates a new platform key per context and rewrites each context's
   SOPS file; old keys stay valid and are recorded under `previous`.
2. Deploy the changed SOPS files to the hosts (`vm-update`/rebuild) and verify
   usage appears under the new key names in `usage`.
3. After the grace period, `prune --grace-days N --yes` deletes the old keys
   and removes them from the manifest.

Never run `prune` before the new keys are live on every consumer, and do not
delete keys from the web UI manually while they are still in the manifest.
