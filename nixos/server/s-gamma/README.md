# s-gamma runtime configuration

This host keeps concrete mail domains, mailbox names, personal names, public
hostnames, address literals, DNS zones, and TLS material
out of the public Nix module. Those values belong in SOPS-managed runtime files
or in provider control panels.

See `contact-intake.md` for the planned public contact form, SMS reachability
verification, and intake portal flow.

## SOPS inputs

The host modules only reference generic secret keys and runtime file paths.
Boot-time helpers render service-specific files from:

```text
secrets/s-gamma-runtime.yaml
secrets/mailbox-*.yaml
```

`secrets/s-gamma-runtime.yaml` owns server-side runtime material:

```text
network/address_env
mail/server/env
dns/knot_conf
dns/zone_001
dns/zone_002
web/contact/env
web/nginx/http_conf
web/redirects/env
```

Mail config is split into two generic secret classes. Filenames are opaque ids;
do not put domains, people, providers, or brand names in them:

```text
secrets/mailbox-001.yaml
secrets/mailbox-002.yaml
secrets/mail-account-001.yaml
secrets/mail-account-002.yaml
```

`mailbox-*.yaml` describes a hosted mail domain/set. `mail-account-*.yaml`
describes one account credential/profile. Hosted accounts are linked by generic
ids inside the encrypted mailbox set:

```text
MAILBOX_DOMAIN=example.com
MAILBOX_MAIL_HOST=mail.example.com
MAILBOX_ACCOUNTS=mail-account-001 mail-account-002
MAILBOX_DEFAULT_ACCOUNT=mail-account-001
```

The account secret stores account-local data:

```text
MAIL_ACCOUNT_LOCALPART=alice
MAIL_ACCOUNT_PASSWORD=change-me
MAIL_ACCOUNT_ALIASES=contact support
MAIL_ACCOUNT_CLIENT=true
MAIL_ACCOUNT_SERVER=true
MAIL_ACCOUNT_LABEL=Example Mail
MAIL_ACCOUNT_DISPLAY_NAME=Alice Example
MAIL_ACCOUNT_RETENTION_DAYS=30
```

Create or edit these secrets from a workstation checkout that already has SOPS
access. Do not run this on the mail server; the server only consumes encrypted
files during activation.

To create another hosted mailbox set:

```bash
mailbox_set=mailbox-003
target="secrets/${mailbox_set}.yaml"
tmp="$(mktemp)"
encrypted="$(mktemp)"
trap 'rm -f "$tmp" "$encrypted"' EXIT

test ! -e "$target"

cat > "$tmp" <<'YAML'
mailbox:
    env: |
        MAILBOX_DOMAIN=example.com
        MAILBOX_MAIL_HOST=mail.example.com
        MAILBOX_ACCOUNTS=mail-account-003 mail-account-004
YAML

sops --encrypt --filename-override "$target" "$tmp" > "$encrypted"
install -m 0600 "$encrypted" "$target"
```

To create a hosted account secret:

```bash
account=mail-account-003
target="secrets/${account}.yaml"
tmp="$(mktemp)"
encrypted="$(mktemp)"
trap 'rm -f "$tmp" "$encrypted"' EXIT

test ! -e "$target"

cat > "$tmp" <<'YAML'
mail:
    account:
        env: |
            MAIL_ACCOUNT_LOCALPART=alice
            MAIL_ACCOUNT_PASSWORD=change-me
            MAIL_ACCOUNT_ALIASES=contact
            MAIL_ACCOUNT_CLIENT=true
            MAIL_ACCOUNT_SERVER=true
            MAIL_ACCOUNT_LABEL=Example Mail
            MAIL_ACCOUNT_DISPLAY_NAME=Alice Example
            MAIL_ACCOUNT_RETENTION_DAYS=30
YAML

sops --encrypt --filename-override "$target" "$tmp" > "$encrypted"
install -m 0600 "$encrypted" "$target"
```

To create a client-only external account, such as Gmail in Geary/aerc, do not
add it to any hosted `MAILBOX_ACCOUNTS` list and set `MAIL_ACCOUNT_SERVER=false`:

```bash
account=mail-account-900
target="secrets/${account}.yaml"
tmp="$(mktemp)"
encrypted="$(mktemp)"
trap 'rm -f "$tmp" "$encrypted"' EXIT

test ! -e "$target"

cat > "$tmp" <<'YAML'
mail:
    account:
        env: |
            MAIL_ACCOUNT_ADDRESS=alice@example.net
            MAIL_ACCOUNT_USERNAME=alice@example.net
            MAIL_ACCOUNT_PASSWORD=app-password
            MAIL_ACCOUNT_CLIENT=true
            MAIL_ACCOUNT_SERVER=false
            MAIL_ACCOUNT_LABEL=Example External
            MAIL_ACCOUNT_DISPLAY_NAME=Alice Example
            MAIL_ACCOUNT_SOURCE=imaps://alice%40example.net@imap.example.net
            MAIL_ACCOUNT_OUTGOING=smtps://alice%40example.net@smtp.example.net
YAML

sops --encrypt --filename-override "$target" "$tmp" > "$encrypted"
install -m 0600 "$encrypted" "$target"
```

To edit existing secrets:

```bash
sops edit secrets/mailbox-003.yaml
sops edit secrets/mail-account-003.yaml
```

To check that secrets decrypt without printing them:

```bash
sops -d --extract '["mailbox"]["env"]' secrets/mailbox-003.yaml >/dev/null
sops -d --extract '["mail"]["account"]["env"]' secrets/mail-account-003.yaml >/dev/null
```

The server discovers hosted `mailbox-*.yaml` secrets, but it only receives
`mail-account-*.yaml` secrets listed in its `local.mail.mailboxSets.accountNames`
whitelist. Client-only external accounts stay off that server list. Home Manager
mail clients discover all account secrets and include external accounts where
`MAIL_ACCOUNT_CLIENT=true` and `MAIL_ACCOUNT_SERVER=false`.

If `SOURCE` and `OUTGOING` are omitted for a hosted client account, the mail
clients derive them from `MAILBOX_MAIL_HOST`. Use explicit values for external
providers or when a provider needs different IMAP and SMTP hosts.

Client account order is default-aware. For hosted accounts, set
`MAILBOX_DEFAULT_ACCOUNT=mail-account-001` or
`MAILBOX_DEFAULT_ADDRESS=alice@example.com` in exactly one mailbox set. For a
client-only external account, set `MAIL_ACCOUNT_DEFAULT=true`. aerc and Geary
render default accounts first and then render the remaining client accounts in
the normal discovered order. On `s-gamma`, that one hosted default mailbox set
is also the source of truth for the canonical website domain. Activation fails
when no hosted set, or more than one hosted set, contains a default marker.

The reusable mail-server profile supports account-driven retention, but
`s-gamma` disables it. No account secret can enable `doveadm expunge` on this
host. Inbox cleanup is performed only by moving messages to stable destination
mailboxes; `Junk` is a destination, never a deletion queue.

The profile also ships a DANE consistency guardrail. `<host>-mail-dane-tlsa-check`
derives the hosted domain list from the rendered Postfix `vdomains` (no domain
names are stored in this repository), computes the live mail leaf SPKI SHA-256,
and compares it with each domain's published `_25._tcp` TLSA. A domain passes when
at least one published `3 1 1` pin matches; a domain fails only when it publishes
`3 1 1` pins and none of them match, in which case the unit prints the exact
value to publish. It is a oneshot with no `wantedBy`, so it runs nightly via
`<host>-mail-dane-tlsa-check.timer` (not at boot) or on demand. Disable with
`profiles.mail.server.daneTlsaCheck.enable = false`.

The network address env secret is a shell env file for provider addresses:

```text
PUBLIC_IPV4=...
WEB_IPV6=...
WEB_IPV6_PREFIX_LENGTH=...
NETWORK_INTERFACE=...
```

DNS and nginx runtime config are included from SOPS-managed files. Put zone
names, record targets, address literals, `server_name` values, and backend
targets there instead of in public Nix. Add another
`dns/zone_NNN` secret when the authoritative server must serve an additional
zone, and include it from the SOPS-managed Knot config.

The web contact env secret is a shell env file for the contact form backend:

```text
WEB_SITE_NAME=Example
WEB_CONTACT_MAILBOX_SET=mailbox-001
WEB_CONTACT_ACCOUNT=mail-account-003
WEB_FORM_SMTP_AUTH_FROM_ACCOUNT=false
SMTP_HOST=...
SMTP_PORT=...
SMTP_STARTTLS=...
CONTACT_FROM=...
CONTACT_SUBJECT=...
TOKEN_SECRET=...
```

`WEB_CONTACT_ACCOUNT` links the webpage to one generic
`secrets/mail-account-*.yaml` id. `WEB_CONTACT_MAILBOX_SET` selects the hosted
mailbox set/domain when the same account id appears in more than one
`MAILBOX_ACCOUNTS` set. The webpage environment renderer derives
`WEB_CONTACT_EMAIL`, `CONTACT_FROM`, `SMTP_HOST`, `SMTP_PORT`, and
`WEB_SITE_DOMAIN`, `WEB_SITE_URL`, `CONTACT_SITE_URL`, and the redirect target
from the same mailbox/account secrets that configure mail. Do not duplicate
those canonical values in `web/contact/env` or `web/redirects/env`.

Use `WEB_PUBLIC_CONTACT_ACCOUNT` plus `WEB_PUBLIC_CONTACT_MAILBOX_SET` and
`WEB_FORM_ACCOUNT` plus `WEB_FORM_MAILBOX_SET` when the public contact address
and the form sender should be different account ids. Explicit
`WEB_CONTACT_EMAIL`, `CONTACT_FROM`, `SMTP_HOST`, or `SMTP_PORT` values in
`web/contact/env` still override derived values.

Keep public site text and URLs in `web/contact/env` with generic variable names,
not in Nix modules or static HTML. Useful optional public fields are:

```text
WEB_SITE_TITLE=Example | Offensive security vanuit Nederland
WEB_SITE_DESCRIPTION=Example levert securityonderzoek.
WEB_CONTACT_PHONE=+31 00 000 0000
WEB_CONTACT_PHONE_HREF=tel:+31000000000
WEB_LEGAL_ENTITY=Example, eenmanszaak in oprichting
WEB_LEGAL_UPDATED=1 januari 2026
WEB_FOOTER_TAGLINE=Offensive security vanuit Nederland.
```

The Python backend serves RFC 9116 `security.txt` dynamically from
`/.well-known/security.txt`; `/security.txt` permanently redirects to that
location. By default it uses `WEB_CONTACT_EMAIL`, the selected canonical domain,
and an expiry six months after the request. Override fields only when needed:

```text
WEB_SECURITY_CONTACT=mailto:security@example.com
WEB_SECURITY_CANONICAL=https://example.com/.well-known/security.txt
WEB_SECURITY_EXPIRES=2027-01-01T00:00:00Z
WEB_SECURITY_LANGUAGES=nl,en
WEB_SECURITY_POLICY=https://example.com/security-policy
```

The endpoint is only served when the request host equals the derived canonical
domain. Redirect hosts continue to serve their interstitial for every path.

Web redirects are configured from a separate SOPS env secret:

```text
WEB_REDIRECT_DOMAINS=example.net www.example.net
WEB_REDIRECT_STATUS=301
```

To add another web-only redirect domain, keep the concrete domain in
`web/redirects/env`, point DNS A/AAAA records at this host, and include the same
names in `MAIL_TLS_DOMAINS` so the shared runtime certificate covers HTTPS. The
public Nix module only enables `profiles.nixos.web.redirect-domains`; redirect
domain names should not be committed outside encrypted SOPS data. The target is
always derived as `https://<canonical-domain>` from the single default mailbox
set.

Shared mailbox access is ACL-driven. Non-client mail accounts are automatically
shared only to client mail accounts in the same hosted mailbox set/domain.
`MAIL_SHARED_*` entries may add explicit same-domain ACLs from SOPS, but they
are not needed for normal account-to-client sharing. The
`<host>-mail-shared-subscriptions` unit refreshes the Dovecot sharing map,
subscribes users to explicitly managed same-domain shared mailbox folders, and
rebuilds the Postfix sender-login map for ACL entries with the `post` right. On
`s-gamma` it is started by Dovecot, by `multi-user.target`, and by a periodic
reconciliation timer. Newly declared mailbox sets therefore require no
client-side subscription settings and converge again after transient failures.
Reconciliation first builds and validates the complete desired projection. It
then atomically replaces each user's subscription file while retaining
unmanaged subscriptions. A failed ACL lookup or incomplete discovery leaves
all previous subscriptions untouched; clients never observe a global
clear-and-gradual-rebuild window.
Set `profiles.mail.server.sharedNamespaceIncludeDomain = true` for deployments
that need disambiguation across multiple shared domain listings, yielding
`s/example.com/contact`. Set `profiles.mail.server.sharedExplicitInbox = true`
when clients should see the shared inbox as `s/example.com/contact/INBOX`
instead of `s/example.com/contact`. Set
`profiles.mail.server.sharedInheritInboxAcl = true` when Dovecot should use the
shared INBOX ACL as the default ACL for the owner's other mailboxes, so clients
can see the shared folder tree without declaring a fixed folder list in Nix.

Mail certificate hostnames are SOPS-driven. Set `MAIL_TLS_DOMAINS` in the mail
server env secret when the mail certificate needs more names than `MAIL_FQDN`.
`MAIL_ACME_EMAIL` is optional; it defaults to `postmaster@$MAIL_FQDN`.

The outbound Postfix identity follows the single mailbox set carrying
`MAILBOX_DEFAULT_ACCOUNT`/`MAILBOX_DEFAULT_ADDRESS`: that set's
`MAILBOX_MAIL_HOST` is announced as `myhostname`, `smtp_helo_name` and
`smtpd_banner`, and its `MAILBOX_DOMAIN` becomes `mydomain`/`myorigin`.
`MAIL_FQDN` stays the ACME/primary name. Keep the reverse DNS (PTR) of the
sending addresses aligned with that `MAILBOX_MAIL_HOST` so forward-confirmed
reverse DNS (FCrDNS) passes for outbound mail.

`MAILBOX_CATCHALL` redirects mail for addresses in that domain that are neither
accounts nor explicit aliases to `<catchall>@<canonical-domain>`. Because
Postfix checks `virtual_alias_maps` before `virtual_mailbox_maps`, the renderer
emits an identity alias (`address address`) for every real account so the
catch-all cannot shadow it; role aliases such as `abuse@` and unknown addresses
still fall through to the catch-all. Mail for domains that are not hosted is
rejected by `smtpd_relay_restrictions` (`reject_unauth_destination`), so the
server is not an open relay.

## Module layout

- `network.nix`: provider address SOPS env and runtime address setup
- `cert.nix`: ACME certificate renewal and runtime certificate paths
- `dns.nix`: Knot authoritative DNS, zone secrets, DNS firewall ports
- `mail.nix`: Postfix, Dovecot, Rspamd, mail secrets, mail firewall ports
  (25/465/587/143/993), and the `mail-dane-tlsa-check` service/timer
- `web.nix`: runtime webpage sync, contact backend, nginx (the reusable web
  profile, not this file, owns the :80/:443 firewall ports)

## Web runtime

The webpage source is not fetched during Nix evaluation.
`<host>-webpage-sync.service` clones or updates the `main` branch of
`esp0xdeadbeef/www` at runtime using `/run/secrets/gh-token`, then runs that
checkout's `deploy/sync-runtime.sh` to update:

```text
/persist/srv/www/app
```

The source checkout itself lives at `/persist/srv/www/source`. This avoids
private GitHub fetches during `nixos-rebuild`. Runtime flake builds import the
checkout as a local build input for pinned frontend, favicon, Python, and font
outputs; the PAT and SOPS values never enter the store.

Application deployment logic belongs to the `www` repository. Besides
`sync-runtime.sh`, it owns `render-environment.sh`,
`prepare-nginx-runtime.sh`, `reload-after-sync.sh`, and the legacy provider-data
cleanup. The public Nix module only supplies SOPS paths, service identities,
ordering, runtime paths, and the PAT-authenticated bootstrap needed before those
scripts exist. Read the `www` README before changing sync masks or runtime
behavior.

Preview-only website tooling must be controlled from encrypted runtime env, not
from public Nix. For temporary logo inspection and SVG generation, keep these in
`web/contact/env`:

```bash
WEB_LOGO_INSPECTION_ENABLED=true
WEB_PREVIEW_TOOLS_EXPIRES_ON=2026-08-01
WEB_LOGO_GENERATION_MODEL=deepseek-v4-pro
WEB_LOGO_GENERATION_API_KEY=...
```

The website backend disables the preview route on and after the expiry date. The
DeepSeek key must stay in SOPS only. Nginx creates explicit
`/__preview/logo-inspectie` locations for the derived `WEB_SITE_DOMAIN`; the same
paths return `404` on every generated redirect, `www`, and mail host. The backend
also checks the request host, so a redirect-domain request cannot reach the tool
through a different proxy configuration.

Runtime-generated SVGs are exposed below
`webpagina/generated-logo-directions/`. The backend deliberately does not
archive raw DeepSeek requests, responses, reasoning, or failed attempts. It
persists only functional review state: SVG metadata with the visible prompt,
private per-SVG chat messages, write-through drafts, notes, and slogans.
Validated SVGs returned inside a discussion are written as new generated files,
attached to the assistant message, and inherit the full discussion thread.
Discussion files are keyed by the SVG content hash, and their full thread is
included as backend-owned context in later generations from that reference. The
runtime manifest derives the selectable apex-domain list from encrypted web
environment values; concrete domains remain outside this repository.

The webpage repository's `backend-runtime` flake package supplies a
service-only `FONTCONFIG_FILE` with ten pinned font packages and a Python
environment containing FontTools and Brotli.
It subsets used glyphs to WOFF2 and embeds them in every newly stored SVG. These
fonts are not added to the host-wide `fonts.packages`, and the browser does not
need them installed or fetched through JavaScript. Embedded font data is removed
from model references before they are sent back to DeepSeek.

The complete runtime app lives persistently under `/persist/srv/www/app`.
`sync-runtime.sh` protects `webpagina/generated-logo-directions/`,
`var/logo-discussions/`, and `var/logo-slogans/` from `rsync --delete`, and
migrates any old `/persist/srv/www/state/` directories once. Periodic syncs and
reboots therefore retain the functional state without runtime symlinks. Old
provider-log directories and legacy raw provider fields are removed.

The backend runs as the dedicated `<host>-webpage` system user, not as `nginx`.
SOPS source files remain `root:root 0400`. A root-owned one-shot renderer reads
mail and web secrets, writes only an explicit allowlist to
`/run/<host>/webpage/env`, and makes that file readable only by the backend.
Nginx receives only its generated HTTP include under
`/run/<host>/nginx`; it cannot read the backend env, mailbox/account source
secrets, DeepSeek key, or SMTP credential. Generated SVGs are public preview
state, while discussions and slogans are mode `0700` state owned by the backend
user.

The inspection UI itself is built by the webpage repository's
`logo-preview-assets` flake package. The sync service verifies the pinned npm
dependency hash, builds the Vue bundle, and replaces
`preview/logo-inspectie/dist` with a symlink to the resulting immutable
`/nix/store/*-logo-inspectie-assets-*` path. A failed frontend build leaves the
existing runtime application untouched. Check the deployed provenance with:

```bash
readlink /persist/srv/www/app/preview/logo-inspectie/dist
readlink /persist/srv/www/app/.backend-runtime
test -d /persist/srv/www/app/webpagina/generated-logo-directions
test -d /persist/srv/www/app/var/logo-discussions
test -d /persist/srv/www/app/var/logo-slogans
```

After committing and pushing webpage changes, restart the sync and app units, or
let the `<host>-webpage-sync.timer` refresh the checkout. The sync service keeps
the existing runtime app when GitHub is temporarily unavailable during boot.
For an immediate refresh:

```bash
systemctl start "$(hostname)-webpage-sync.service"
```

`<host>-webpage.service` runs the backend as `<host>-webpage` from
`/persist/srv/www/app` on localhost. Nginx reverse proxies to it. Preserve that
service identity during manual debugging; running the backend as `nginx` defeats
the credential boundary, while running it as root can hide permission errors.

Expected live behavior:

```text
http://<web-host>/   -> HTTPS redirect without page content
https://<web-host>/  -> page content
```

## Operational checks

Evaluation should not require decrypted secrets:

```bash
nix eval --impure .#nixosConfigurations.s-gamma.config.networking.hostName
nix eval --impure .#nixosConfigurations.s-gamma.config.system.build.toplevel.drvPath
```

Runtime service checks on the host:

```bash
systemctl status postfix.service dovecot.service knot.service nginx.service
systemctl status "$(hostname)-cert-mail.service"
systemctl status "$(hostname)-mail-runtime-config.service"
systemctl status "$(hostname)-webpage-sync.service" "$(hostname)-webpage.service"
```

Cutover checklist:

- keep concrete DNS and address data in SOPS or provider panels
- verify authoritative DNS, reverse DNS, and mail ports before MX cutover
- publish DS data only through the registrar or registry path
- verify DNSSEC with external resolvers after the parent DS is visible

## Meet recordings and transcripts

Galene rooms with three or more presenters record automatically to
`/persist/srv/galene/recordings/<room>/`; recordings stop when fewer than
three presenters remain. A timer runs `whisper-cli` (model `ggml-small.bin`,
pinned by hash in `meet.nix`) over completed recordings and writes both a
per-recording `<name>.txt` and a combined `transcript.txt` in the room
directory. Recordings and transcripts stay downloadable through Galene's
`/recordings/<room>/` page with the room admin credentials, and are kept for
30 days after the room expires.
