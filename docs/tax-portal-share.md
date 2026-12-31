# Tax-document share/PSK workflow

`profiles.web.taxShare` (`profiles/nixos/web/tax-share.nix` +
`profiles/nixos/web/tax-share.py`) serves the secure share/PSK workflow for
sharing tax documents with the accountant. It is the share-layer companion of
the business-context tax-document portal (`ctx-business` on the k3s platform)
and is enabled on the two prod k3s portal hosts (`s-k3s-sigma-prod`,
`s-k3s-tau-prod`).

## SOPS-only secret schema

`secrets/tax-portal-share.yaml` is a flat SOPS document. Its `.sops.yaml` rule
(`^secrets/tax-portal-share\.(env|ya?ml)$`) grants only the operator laptops
and the two prod k3s hosts; `s-agents` is deliberately excluded (no breakglass
or god-mode credential for this workload).

```yaml
tax-portal-share/psk: ...                 # active share PSK
tax-portal-share/previous_psk: ...        # previous generation during grace (may be empty)
tax-portal-share/code: ...                # share code complementing the PSK
tax-portal-share/previous_code: ...       # previous code generation (may be empty)
tax-portal-share/oidc_business_client_id: tax-portal-business
tax-portal-share/oidc_business_client_secret: ...
tax-portal-share/oidc_business_groups: tax-portal-owner,tax-portal-accountant
tax-portal-share/oidc_accountant_client_id: tax-portal-accountant
tax-portal-share/oidc_accountant_client_secret: ...
tax-portal-share/oidc_accountant_groups: tax-portal-accountant
tax-portal-share/oidc_business_slug: tax-portal-business
```

The business root domain is never duplicated here: it is the SOPS-derived
context domain map (`context-domains.json` → `business` = `business.<base>`,
produced from the environment `domains` SOPS value by
`profiles/nixos/containers/materialize-context-runtime.py`). The central
Authentik authority (`auth.<domains-prod>`) is `context-authority.json` or the
base domain of `business.<base>`. The business service host is always
`tax-portal.<business>`. Nothing is a Nix literal.

Invariants enforced by `scripts/rekey tax-portal check` and the service:

- `psk`/`code` non-empty; `previous_psk`/`previous_code` differ from the active
  generation when present (old/new grace).
- Business and accountant OIDC clients are distinct (client id, secret,
  groups); both groups lists are non-empty and differ.
- The same central Authentik issuer authenticates both contexts; server-side
  context authorization rejects a private or unknown client/group.

## Rotation and generation

`scripts/rekey tax-portal` follows the `agent-git` old/new-grace pattern:

```bash
scripts/rekey tax-portal status
scripts/rekey tax-portal check
scripts/rekey tax-portal rotate --dry-run
scripts/rekey tax-portal rotate                  # psk -> previous_psk, code -> previous_code
scripts/rekey tax-portal rotate --rotate-data-key   # after suspected exposure
```

`rotate` generates a new active `psk` and `code`, keeps the old generations in
`previous_psk`/`previous_code` for grace, re-encrypts the document and runs
`sops updatekeys -y secrets/tax-portal-share.yaml`. No value is printed.
The service re-reads its SOPS-materialized files when their mtime changes, so
a rotation takes effect at runtime without a restart; rotate again to retire
the older generation.

## OIDC login and context authorization

`GET /share/oidc/login` redirects to the central Authentik authorize endpoint
at `https://auth.<authority>/application/o/tax-portal-business/authorize/`
with the SOPS business client id and redirect URI
`https://tax-portal.<business>/share/oidc/callback` (one-time `state`).
`GET /share/oidc/callback` exchanges the code at the Authentik token endpoint
with the SOPS business client secret, verifies the returned id_token signature
(RS256 JWKS), issuer, audience, expiry and business group claim, and issues an
owner session only for the business context. A private/unknown client or group
is denied. Owner actions (`/share/create`, `/share/revoke`) accept either the
verified business bearer token or the business OIDC login session with its
per-session CSRF token.

## Share-link semantics

`tax-share.py serve` is a loopback HTTP service (`127.0.0.1:8092` by default).
The module renders a runtime nginx virtual host for `tax-portal.<business>`
with `location ^~ /share/` proxying to it (`/share/` and `/share/healthz`),
plus a runtime business OIDC metadata file (`issuer`, `client_id`,
`redirect_uri`, groups).

Enforced server-side on every request:

- **PSK + share code**: the share exchange requires the runtime active or
  previous-generation PSK (constant-time compare) and, when the share was
  created with a code, the matching code.
- **Expiry, one-time and bounded use**: `expires_at`, `max_uses` and `one_time`
  are checked at exchange; a one-time share is revoked after its single use
  and a bounded share stops after `max_uses` uses. Each exchange consumes one
  use atomically.
- **Scope and cross-scope denial**: `folder` shares allow download of the named
  document only; `upload-only` shares deny download and allow upload into the
  share folder; uploading outside the share folder or downloading another
  document/folder/share is denied.
- **Owner actions**: `POST /share/create` and `POST /share/revoke` require a
  verified business-context OIDC bearer token (`business` role); an accountant
  token cannot create or revoke. Creating returns the exchange URL built from
  the SOPS business domain.
- **CSRF**: every mutating accountant action requires a per-session CSRF token
  bound to the session (missing/wrong token -> 403).
- **Rate limiting**: per-peer and per-link exchange buckets and per-share
  upload/download/revoke buckets; exhaustion returns HTTP 429.
- **Audit without secrets or contents**: JSONL records in
  `<stateDir>/audit.jsonl` contain only `ts`, `event`, `outcome` and sanitized
  identifiers (`role`, `scope`, `share_id`, `detail`). The PSK, code, OIDC
  secrets/tokens, domains and document contents never enter audit rows, pages
  or logs.

## Operator share handoff (SMS / one-time message)

The operator creates a share (for example `tax-share create --owner operator
--scope folder --folder 2025/tax --document letter.pdf --ttl 3600 --max-uses 1
--one-time`, or `POST /share/create` with the business OIDC token) and
delivers two things out-of-band:

1. the exchange link `https://tax-portal.<business>/share/exchange/<selector>`
   (built from the SOPS business domain; never hardcoded); and
2. the share PSK (and code) from the SOPS material.

The default handoff is a one-time message or SMS sent by the operator from
their own device. **No SMS provider is required or hardcoded.** The share
service never sends SMS and never sees the message body; the link and the
PSK are two channels, and the link is useless without the PSK/code.

### Optional SMS provider integration

If an SMS provider is configured separately (operator choice), it is wired on
the operator side, not in this repository:

- keep the provider API token/sender in SOPS (operator-only recipients), never
  in the repo, argv or logs;
- send the link and the PSK/code in the same message (or two messages) from a
  small operator-side script that reads the SOPS material at runtime;
- never log the message body, PSK, code or link;
- the provider integration is optional: absent it, the manual SMS / one-time
  message handoff above is complete.

## Tests

```bash
python3 profiles/nixos/web/tax-share.py --selftest
python3 scripts/test-tax-share.py          # PSK rotation, wrong/expired/reused,
                                           # one-time/bounded, cross-user/scope,
                                           # rate limit, CSRF, OIDC, audit/leak
python3 scripts/check-tax-share-module.py  # real targeted NixOS eval + rendered
                                           # nginx -t of the /share/ vhost + OIDC
scripts/rekey --selftest
```

`test-tax-share.py` always exercises the portal-foundation integration
locally without deploying: the SOPS business host, central Authentik issuer,
`/share/healthz` and the OIDC login route with the business redirect URI. When
`TAX_SHARE_INTEGRATION_URL` names an already-deployed foundation it also probes
that base URL as an extra check.

`check-tax-share-module.py` runs on the local check without deploying: it
evaluates the prod k3s hosts, executes the module's render script against
synthetic SOPS domain/authority material (asserting the business service host,
`/share/` route, central Authentik issuer and business OIDC client distinct
from private), validates the rendered vhost with `nginx -t`, and proves a
missing business domain fails closed.
