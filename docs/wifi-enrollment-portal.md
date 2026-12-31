# WiFi enrollment portal

`profiles.nixos.web.portal` extends the web stack with a loopback portal
service (`profiles/nixos/web/portal.py`) for re-enrolling devices without a LAN
cable. It is not tied to a hardcoded domain or credential.

## Access model

- WiFi credentials are read at runtime from the decrypted SOPS WiFi secret
  (`secrets/s-router-cobalt-wifi.yaml` by default) converted to JSON in a
  private runtime directory. PSKs and SSIDs never enter the Nix store, repo,
  logs, audit records or unauthenticated responses.
- The portal domain is read from `secrets/rotation-notify.yaml`
  (`rotation/notify/portal-domain`) at runtime and builds the enrollment link.
- Access uses the scoped one-time bootstrap-link and server-side session model
  from `nixos/server/s-delta/contact-intake.md`:
  `portal_tokens` stores only `sha256(validator)` with role, site scope and
  expiry; consuming the link marks it used and creates a server-side session
  (hashed token cookie, 7-day expiry). No reusable long-lived bearer link.
- Authorized roles are `operator`, `family` and `parent`. External/unknown
  roles, cross-site sessions, expired or reused invites and unauthenticated
  requests fail closed without revealing SSIDs or PSKs.
- Audit rows record event, outcome, role and site scope only, never invite
  tokens, session cookies, SSIDs, PSKs, recipient addresses or domains.

## Operation

Enable the profile on the chosen portal host and proxy its loopback listener
through nginx. Create a one-time invite on that host (the state DB, runtime
WiFi JSON and SOPS domain file are owned by the `${hostname}-portal` service
user, so run the CLI as that user):

```bash
sudo -u "$(hostname)-portal" wifi-portal invite --role parent --site cobalt
```

The command prints the one-time link using the SOPS domain. The authenticated
page shows the alias mapping (`access-client`, `access-clients`,
`access-clients-vpn`, plane names) to the current generation SSID and PSK plus
the enrollment instructions/link.

Hermetic self-test (mock WiFi JSON, mock domain, loopback HTTP, authorized
parent/family view, unauthorized/expired/reused/external/cross-site denial, no
credential/token leakage):

```bash
python3 profiles/nixos/web/portal.py selftest
```

## Mail sorting rules WebUI

The same authenticated private portal exposes `/portal/rules` for the
operator-owned per-domain/per-sender/per-subject mail sorting rules used by the
move-only classifier (`profiles.nixos.mail.classifier`). The rules are stored
in the portal's private SQLite database, never in repository plaintext, and the
classifier reads that database read-only on each analyzer run so edits apply
on the next run without a restart.

- Only the `operator` role may edit; `family`/`parent` see a read-only view and
  `external`/unauthenticated sessions are denied. Server-side role checks,
  a per-session CSRF token derived from the session cookie, and a per-session
  mutation rate limit guard every POST.
- Each edit is validated (`domain`/`sender`/`subject` selectors,
  `inbox`/`sorted`/`trash`/`junk` destination, priority, override, confidence,
  note) and written to an append-only per-rule version table; `rollback`
  restores a prior version as a new version.
- Audit rows record rule events, role and outcome only, without message
  payloads, addresses, notes, tokens or secrets.
