# Fleet binary cache and prebuild authority: activation and rollback

Status: captured on `testing` (base commit `8e971fa`). The cache server,
signing-key wiring and prebuild timers are configured in Nix; this document
records what exists, the evidence that it is live and trusted, and the operator-approved,
one-host-at-a-time activation + rollback procedure. No `nixos-rebuild` was
run to produce this document.

## 1. Current configuration

### Cache server (producer)

- Host: `s-sigma` (nebula `100.64.0.16`), `nixos/server/s-sigma/default.nix`:
  `local.nix.cacheServer = { enable = true; bindAddress = "100.64.0.16"; secretKeyFile = config.sops.secrets.s-cache-signing-key.path; }`.
- Implementation: `profiles/nixos/nix/cache-server.nix` — harmonia
  (`services.harmonia.cache`), `bind = 100.64.0.16:5000`, `workers = 4`,
  `systemd.sockets.harmonia.socketConfig.FreeBind = true` (binds before
  `nebula.mesh` exists), firewall port 5000 open.
- Signing: harmonia signs every narinfo with `s-cache-1` from the SOPS key
  path; `nix.settings.secret-key-files` on `s-sigma` evaluates to
  `["/run/secrets/s-cache-signing-key", "/run/secrets/nix-cache-signing-key"]`.
- Signing-key secret wiring (encrypted values never read here):
  - `secrets/s-cache-signing-key.yaml` (SOPS key `nix-binary-cache-secret-key`;
    `.sops.yaml` rule `^s-cache-signing-key\.ya?ml$` recipients: `s-sigma`,
    `s-tau`, `l-esp-deadbeef`, `s-agents` u/r) is mounted on `s-sigma` as
    `sops.secrets.s-cache-signing-key` → `/run/secrets/s-cache-signing-key`
    (root, `0400`) and used by both harmonia and `s-sigma`'s
    `remoteBuilderServer.cacheSigningKeyFile`.
  - `s-tau` reads the same file as `sops.secrets.nix-cache-signing-key` →
    `/run/secrets/nix-cache-signing-key` and uses it for
    `remoteBuilderServer.cacheSigningKeyFile`, so paths built on either server
    verify against the single public key
    `s-cache-1:oBfqRJpqBWdXAY+iJMKNeCn9zJhyW6fAKCC/0obLxeM=`.
- Public identity: `library/binary-cache-identities.nix` entry `fleet` =
  `http://100.64.0.16:5000` + `s-cache-1:...`; consumers derive both the
  substituter URL and the trusted key from this one entry.

### Client cache profile

- `profiles/nixos/nix/binary-cache.nix` (`local.nix.binaryCache`): off by
  default; when enabled it asserts `url != null` and `publicKeys != []`, then
  sets `extra-substituters = [ "<url>?priority=30" ]`,
  `extra-trusted-public-keys`, `fallback = true`, `connect-timeout = 5`.
- Wired on for fleet hosts through
  `profiles/nixos/nix/remote-builder-client.nix` (every remote-builder client
  imports it, enabled by default) and on `s-agents` directly
  (`nixos/virtual-machine/nixos-shell-vm/s-agents/default.nix`).
- Registry-driven hosts (`s-nodus`, `s-gamma`, `l-portal`, …) derive from the
  same `library/binary-cache-identities.nix` `fleet` entry.

### Prebuild authority (single timer pair)

- `profiles/nixos/nix/prebuild-authority.nix` (`local.nix.prebuild`) runs
  `fleet-prebuild.service` + `fleet-prebuild.timer`: warms every host toplevel
  for the current `flake.lock` hash (stamp
  `/persist/var/lib/fleet-prebuild/last-built-flake-lock`), copying from a peer
  (`nix copy --from ssh-ng://…`) before building. The copy uses
  `--no-check-sigs` because peer outputs are signed with the cache key and the
  receiving daemon would otherwise reject unsigned peer copies; clients still
  verify `s-cache-1`.
- `s-sigma`: `local.nix.prebuild = { enable = true; schedule = "03:30"; copyPeers = [ "ssh-ng://nix-ssh@100.64.0.17" ]; }` — the single
  authority per the comment in `nixos/server/s-sigma/default.nix`.
- `s-tau`: second warmer/mirror, `schedule = "15:30"` (12 h later),
  `copyPeers = [ "ssh-ng://nix-ssh@100.64.0.16" ]`. The 12 h offset and peer
  copy make the two complementary rather than duplicated.
- No other host has a `fleet-prebuild` timer (eval below).

## 2. Evidence (commands + observed output, 2027-01-01, `s-agents`)

### Cache endpoint reachable and serving

```sh
curl -fsS -m 6 http://100.64.0.16:5000/nix-cache-info
```
```
StoreDir: /nix/store
WantMassQuery: 1
Priority: 50
```

```sh
curl -sS -m 10 http://100.64.0.16:5000/00026zqyjdri91ivkdr711r7d367z845.narinfo
```
```
StorePath: /nix/store/00026zqyjdri91ivkdr711r7d367z845-X-Restart-Triggers-container-access-mgmt
URL: nar/00y5imjnx4173snmqx62nz6wr4n32yjgwjbwl68xd84m231i4inr.nar?hash=00026zqyjdri91ivkdr711r7d367z845
Compression: none
FileHash: sha256:00y5imjnx4173snmqx62nz6wr4n32yjgwjbwl68xd84m231i4inr
FileSize: 280
NarHash: sha256:00y5imjnx4173snmqx62nz6wr4n32yjgwjbwl68xd84m231i4inr
NarSize: 280
References: gbll5vlyl8yjzs32as6qm095m2mymh17-etc-nixos-containers-access-mgmt.conf wh4x6776pc6iz69dsric2jnvywlvkk7h-nixos-system-access-mgmt-26.05pre-git
Deriver: vryklh1skr9bsbz860hr3cqyz40lpn0j-X-Restart-Triggers-container-access-mgmt.drv
Sig: s-cache-1:nD0fL/TTSP4ABsxMM50breYHV14LMhzfHkk8EedacpzumT3RUlTyPhNq2ktJTLzhXIWlxpRBYHDApFT7KD1rAQ==
Sig: s-sigma-builder-1:AleZ8OO47kND5zFA5cRC7N6wi15Ox5jdRtL4uujtLFjvex8fUz+rEi6rkhAwNT8ZEyIY0BndBWg+3/hgkYATCw==
```

### Dry-run fetch verifying signature trust

`nix store verify --store http://100.64.0.16:5000` only checks local validity,
and `nix path-info --store` short-circuits for a path already in the local
store, so the dry-run copies from the cache into an empty chroot store
(`local?root=`), forcing the NARs to be fetched and signature-checked against
the client's trusted key.

```sh
P=/nix/store/00026zqyjdri91ivkdr711r7d367z845-X-Restart-Triggers-container-access-mgmt
NIX_CONFIG='trusted-public-keys = s-cache-1:oBfqRJpqBWdXAY+iJMKNeCn9zJhyW6fAKCC/0obLxeM=
require-sigs = true
substituters =
extra-substituters = ' \
nix copy --from http://100.64.0.16:5000 --to "local?root=/tmp/cachetest/root5" "$P"
```
Tail of output (`rc=0`; 481 closure paths copied into the empty root store):
```
copying path '/nix/store/wh4x6776pc6iz69dsric2jnvywlvkk7h-nixos-system-access-mgmt-26.05pre-git' from 'http://100.64.0.16:5000'...
copying path '/nix/store/gbll5vlyl8yjzs32as6qm095m2mymh17-etc-nixos-containers-access-mgmt.conf' from 'http://100.64.0.16:5000'...
copying path '/nix/store/00026zqyjdri91ivkdr711r7d367z845-X-Restart-Triggers-container-access-mgmt' from 'http://100.64.0.16:5000'...
rc=0
481
```

Negative control with a wrong trusted key (same command, key
`s-cache-1:AAAA…`):
```
error (ignored): cannot add path '/nix/store/2wcyss6klfw6ai6pwh38afccldvhnjm6-dns-root-data-2025-04-14' because it lacks a signature by a trusted key
error: cannot add path '/nix/store/38pz9khf6ic5c72dcg0v6j4bzrsk537n-etc-systemd-user-preset-00-nixos.preset' because it lacks a signature by a trusted key
rc=1
```
Acceptance depends on the configured `s-cache-1` key, not on the peer.

### Flake check

```sh
nix flake check --all-systems --no-build
```
Observed tail (`rc=0`, 16m16s):
```
checking NixOS configuration 'nixosConfigurations.s-nodus-cross-x86_64'...
checking NixOS configuration 'nixosConfigurations.l-portal-unstable-cross-x86_64'...
checking NixOS configuration 'nixosConfigurations.l-portal-cross-x86_64'...
all checks passed!
```

### Per-host targeted evals

Expression (per host `H`):
```sh
nix eval --json .#nixosConfigurations.H.config --apply 'c: {
  sub = c.nix.settings.extra-substituters;
  keys = c.nix.settings.extra-trusted-public-keys;
  prebuildEnable = c.local.nix.prebuild.enable or false;
  cacheServerEnable = c.local.nix.cacheServer.enable or false;
  timer = c.systemd.timers.fleet-prebuild.timerConfig.OnCalendar or null;
  cacheEnable = c.local.nix.binaryCache.enable or false;
  trustedBuilderKeys = c.local.nix.remoteBuilderClient.trustedBuilderKeys or [];
  builders = map (b: b.hostName) c.nix.buildMachines;
}'
```
Observed results:

| host | cacheServer | prebuild | timer | cacheEnable | extra-substituters |
|---|---|---|---|---|---|
| s-sigma | true | true | 03:30 | true | numtide, `http://100.64.0.16:5000?priority=30`, cuda |
| s-tau | false | true | 15:30 | true | `http://100.64.0.16:5000?priority=30`, numtide, cuda |
| l-esp | false | false | null | true | `http://100.64.0.16:5000?priority=30`, numtide, cuda |
| l-portal | false | false | null | true | `http://100.64.0.16:5000?priority=30`, cuda |
| l-envil | true (local cache on 100.64.0.13:5001, autopersist key — not the fleet cache) | false | null | true | `http://100.64.0.16:5000?priority=30`, numtide, cuda |
| s-nodus | false | false | null | true | `http://100.64.0.16:5000?priority=30` |
| s-gamma | false | false | null | true | `http://100.64.0.16:5000?priority=30` |
| s-agents | false | false | null | true | `http://100.64.0.16:5000?priority=30`, numtide |

The caches above are the hosts where the fleet cache/builder config is
affected. `s-nodus` also trusts `s-sigma-builder-1:sHbOqLhahiX+B0k2ZFo6FzQ0voFRZvomA5Apr3FX7JI=`
via `remoteBuilderClient.trustedBuilderKeys`; `s-sigma` and `s-tau` carry
`cacheSigningKeyFile` (see §1). No `fleet-prebuild` timer exists anywhere
else in `lib.hosts` (`fleet-prebuild.service`/`fleet-prebuild.timer` eval on
`s-sigma` and `s-tau` only).

Every listed host has `s-cache-1:oBfqRJpqBWdXAY+iJMKNeCn9zJhyW6fAKCC/0obLxeM=`
in `extra-trusted-public-keys`; `l-portal`, `s-gamma`, `s-nodus`, `s-agents`
have the fleet entry only (plus any registry/builder keys where shown).
`fleet-prebuild.service` and `fleet-prebuild.timer` exist on `s-sigma` and
`s-tau` and nowhere else. `s-sigma` harmonia evaluates to
`/nix/store/...-harmonia-3.3.0/bin/harmonia-cache` with settings
`{"bind":"100.64.0.16:5000","max_connection_rate":256,"priority":50,"workers":4}`
and socket `{"FreeBind":true,"ListenStream":"100.64.0.16:5000"}`.

Also evaluated across the whole registry (`lib.hosts`): all
`remoteBuilderClient` hosts (l-envil, l-esp, l-portal, l-portal-unstable,
s-agents, s-gamma, s-nodus, s-nodus-nixos-hardware, s-sigma, s-tau) have
`local.nix.binaryCache` and the fleet substituter; `s-llm-inference` has none
(not a builder client).

## 3. Activation checklist (operator-approved, one host at a time)

Preconditions (once):
1. `curl -fsS http://100.64.0.16:5000/nix-cache-info` from `s-agents` returns
   the 3-line cache info.
2. The dry-run copy above exits 0 and the negative control exits 1.
3. Latest `nix flake check --all-systems --no-build` on the commit to deploy
   is green (see §2).
4. Confirm the host has a previous system generation to roll back to:
   `ssh root@<host> 'nix-env -p /nix/var/nix/profiles/system --list-generations'`.

Per host (order: `s-sigma`, `s-tau`, then `l-esp`, `l-envil`, `l-portal`,
`s-gamma`, `s-nodus`, `s-agents`; any host may go first once the preconditions
hold, but only one at a time):
1. Evaluate the host's settings:
   `nix eval --json .#nixosConfigurations.<host>.config.nix.settings.extra-trusted-public-keys`
   — must contain `s-cache-1:oBfqRJpqBWdXAY+iJMKNeCn9zJhyW6fAKCC/0obLxeM=`.
2. Build the closure on the operator host:
   `nix build .#nixosConfigurations.<host>.config.system.build.toplevel --no-link --print-out-paths`
3. Deploy (operator only; never `nixos-rebuild` from `s-agents` for `s-agents`
   itself — use the hypervisor `vm-rollout` for the VM):
   - Bare metal: `nixos-rebuild switch --flake .#<host> --target-host root@<host> --use-remote-sudo`
   - `s-agents` VM (from `s-sigma`): `sudo vm-rollout s-agents`
4. Verify on the host:
   - `nix config show | rg '^extra-substituters|^extra-trusted-public-keys'`
   - `nix path-info --store http://100.64.0.16:5000 <path>` works
   - `systemctl --failed` clean; `journalctl -u nix-daemon` shows no signature
     errors.
5. Record the new generation:
   `ssh root@<host> 'readlink -f /nix/var/nix/profiles/system'` and the
   generation number from `--list-generations`.

## 4. Per-host rollback

1. Note the current generation number from
   `nix-env -p /nix/var/nix/profiles/system --list-generations`.
2. Roll back to the previous generation:
   - Bare metal: `ssh root@<host> 'nix-env -p /nix/var/nix/profiles/system --switch-generation <N-1> && /nix/var/nix/profiles/system/bin/switch-to-configuration switch'`
     (or `nixos-rebuild switch --rollback --target-host root@<host> --use-remote-sudo`)
   - `s-agents`: `sudo vm-rollout s-agents` with the previous host image (the
     manager keeps the previous candidate; `vm-status s-agents` shows it).
3. Verify: the host's `nix config show` no longer lists the fleet substituter
   (or lists only its prior substituters), `systemctl --failed` clean, and the
   cache key is no longer in `extra-trusted-public-keys`.
4. If the failure is on `s-sigma` (the cache server), roll `s-sigma` back
   first; clients fail soft (`fallback = true`, `connect-timeout = 5`) and keep
   building locally, so no client rollback is required for a cache outage.
5. Keep the previous generation and the `s-cache-1` key until every host and
   the independent bare-metal fallback (`s-tau`) have passed; never rotate or
   prune the key during activation.

If the signing key is suspected compromised: do not regenerate it per boot —
rotate with `sops` + `.sops.yaml` (recipients `s-sigma`, `s-tau`,
`l-esp-deadbeef`, `s-agents`), update `library/binary-cache-identities.nix`'s
`fleet.publicKey`, rebuild `s-sigma`/`s-tau`, then clients; all paths signed
with the old key become untrusted and will be rebuilt/warmed by `fleet-prebuild`.
