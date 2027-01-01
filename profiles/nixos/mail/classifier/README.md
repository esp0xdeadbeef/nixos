# Move-only mail classifier

This profile classifies hosted IMAP inboxes through a declaratively selected
Ollama model. It is designed as a reconciliation service: mailbox-set secrets
are discovered by the host configuration, and every hosted client account is
processed without adding per-domain code.

## Safety boundary

The service may:

- list and select private and same-domain shared inboxes;
- fetch messages with `BODY.PEEK[]`, without marking them read;
- create and subscribe fixed destination mailboxes;
- append internal feedback and reply messages with the `\Draft` flag;
- move a message atomically with `UID MOVE`.

It may not copy, delete, expunge, set `\Deleted`, or fall back to a
copy-and-delete sequence. It also has no SMTP transport and cannot send a
draft. Before Python starts, the runner removes every `MAIL_ACCOUNT_*` and
`MAILBOX_*` variable, including any unrelated SMTP settings, and exports only
the minimum IMAP connection fields. The system closure depends on a static
Python AST validation which rejects `COPY`, `DELETE`, `EXPUNGE`, `STORE`, SMTP
imports and send methods, dynamic UID commands, and any UID command other than
`SEARCH`, `FETCH`, or `MOVE`. The VM therefore fails to build if either the
move-only or no-send boundary is crossed.

`Junk` is an ordinary destination mailbox. It is never treated as a retention
or deletion queue.

The client requests capabilities again after login because Dovecot exposes
mailbox commands such as `MOVE` only in its authenticated capability set.
Missing or failed post-login capability discovery aborts the run before mailbox
selection; the code never guesses that MOVE support is present.

## Feedback and reply drafts

Every active classification creates an internal message under
`Drafts/Classifier Feedback` containing the fixed label, confidence and a
short Dutch reason. For legitimate human correspondence that benefits from a
response, Ollama may additionally create a clean, ready-to-review reply under
`Drafts/Classifier Replies`. Junk, newsletters, receipts and automated
notifications never receive reply drafts. That exclusion is enforced after the
model response as well, so an incorrect `reply_recommended` value cannot bypass
it.

Feedback is addressed from and to the mailbox itself and marked
`Auto-Submitted`; reply drafts are addressed to the parsed `Reply-To` or
`From` address but are only appended through IMAP. Both carry `\Draft` and
`\Seen`. A deterministic per-source-UID fingerprint is searched before append,
so an interrupted run can finish its MOVE without creating duplicate drafts.
The original source is reselected after draft work and only then moved with
`UID MOVE`.

Reasons and proposed reply bodies stay inside the mailbox. The journal records
only generic ids, label, confidence and whether a draft was created; it never
records message content, reason text or the proposed reply.

Only private `INBOX` and direct shared mailbox roots are model-classified.
Messages in `Sorted/*`, `Drafts/*`, and other nested folders are never
reclassified. Feedback is created for new model classifications; already-sorted
messages are deliberately not backfilled.

## Trusted senders

A runtime SOPS env file (`secrets/mail-trusted-senders.yaml`, key
`trusted_senders/env`) carries the trusted sender lists. No sender address or
domain is stored in the repository or in the generated Nix store config. The
classifier reads:

- `MAIL_TRUSTED_SERVICE_SENDERS`: comma/whitespace-separated addresses or
  domains of legitimate services; domain entries also match subdomains.
- `MAIL_TRUSTED_CUSTOMER_SENDERS`: optional static customer addresses.
- `AUTHENTIK_API_URL` and `AUTHENTIK_API_TOKEN`: optional prod Authentik API
  endpoint and read-only token. When both are set, active users in
  `AUTHENTIK_CLIENT_GROUP` (default `autopersist-clients`) are fetched at run
  start; use the prod Authentik endpoint only. A configured but incomplete or
  failing API aborts the run instead of risking customer mail being classified
  as junk.

Matched service mail is moved to `Sorted/Services`; matched customer mail is
moved to `Sorted/Customers` (both relative to the inbox or shared root). These
messages skip Ollama, safety classification, feedback drafts and reply drafts,
and create/subscribe the destination mailbox like any other classifier move.
The journal records only the generic category, account, source id and hashed
mailbox id; it never records the sender address.

Junk is never model-classified, but the deterministic trusted-sender check also
sweeps `Junk` for allowlisted senders and moves matching messages to their
trusted destination (newest 1000 messages per run). This rescues legitimate
service/customer mail that the model previously sorted into junk without ever
running the model on junk.

IMAP list operations use a literal empty reference name and quote both mailbox
names and wildcard patterns. This is significant with Python `imaplib`: a
Python empty string omits the reference argument, and an unquoted wildcard is
not a valid Dovecot list pattern.

## Sorting rules

Operators can define per-domain/per-sender/per-subject sorting rules through
the authenticated private WebUI (`/portal/rules` on the private portal). The
rules live in the private portal SQLite database (`profiles.web.portal`'s
`portal.db`), never in repository plaintext; the classifier reads that database
read-only on every run (`rulesDbPath`, default `/persist/srv/portal/portal.db`)
so rule edits apply on the next analyzer run without a restart loop.

Each rule names a domain, sender or subject selector (all non-empty selectors
must match), a destination (`inbox`, a `sorted` folder, `trash` or `junk`), a
priority (0-1000), an `override` flag, a confidence and a note. An `override`
rule always wins over the model label; a non-override rule only wins when its
priority beats the model confidence scaled to 0-1000 (otherwise the model
label decides). The most specific matching enabled rule wins. Rules are
validated, audited (no message payloads or secrets), versioned per edit and can
be rolled back in the portal database. Rule evaluation keeps the move-only
safety boundary: destinations are only `INBOX`/`Sorted/*`/`Trash`/`Junk` and
nothing is ever copied, deleted or expunged.

## Poison messages and model errors

Every message failure is bounded, so one bad message can never stall an
account:

- A malformed/failed model response (`JSONDecodeError`, schema/HTTP 4xx) is a
  per-message error. The message's attempt count is persisted in
  `stateFile` (`/var/lib/mail-classifier/poison-state.json`), the account keeps
  processing the rest of its mail, and after `poisonMaxAttempts` failed runs
  the message is moved to `quarantineMailbox` (`Quarantine`) and its state is
  cleared. The journal records only the opaque `message_id` (a hash of the
  UID), account/source ids and error name — never sender, subject or body.
- A model transport error (unreachable endpoint, timeout, 5xx) aborts the
  account without touching the message: every message would fail, so
  quarantining would only lose mail. The timer retries the account.
- The service no longer uses `Restart=on-failure` (which flapped
  active/auto-restarting on a single bad message). The timer keys off
  `OnUnitInactiveSec`, and a one-shot retry timer re-runs a failed service
  after `failureRetrySec`.

## Trash-first arrival

With `trashFirst = true`, new inbound mail is filed into `Trash` at delivery
(a Dovecot Sieve script on the mail host, `rules/trash-first.sieve`). The
classifier then promotes each message from `Trash` to `Inbox`/`Sorted/*` (or
`Junk`/quarantine). Nothing is rejected, bounced, relayed or expunged, so a
false positive stays recoverable in `Trash` (or `Quarantine`); the operator
can move it back or add an `inbox` sorting rule. The Sieve script only picks a
mailbox — it never emits a DSN, auto-reply or forward.

## Tests

The hermetic test suite uses synthetic addresses and local mock IMAP/HTTP
servers (including the real Ollama safety-scan and classification HTTP paths)
and is wired into the classifier Nix validation:

```sh
python3 profiles/nixos/mail/classifier/classifier.py --self-test
python3 profiles/nixos/mail/classifier/rules.py
python3 profiles/nixos/mail/classifier/test_trusted_senders.py
python3 profiles/nixos/mail/classifier/test_rules.py
python3 profiles/nixos/mail/classifier/test_recovery.py
```

## Discovery and scheduling

The runner reads protected mailbox-set profiles on every invocation. It
processes only accounts declared both server-side and client-facing, which
prevents duplicate traversal by every shared mailbox owner. A mailbox set added
through the normal secret-and-rebuild workflow is included automatically when
the host sets `local.mail.mailboxSets.names = null`.

The classifier runs one minute after boot and then every fifteen minutes.
Runs cannot overlap because the classifier is a single systemd oneshot service.
A failed run is retried after one minute; once a run succeeds, the normal
fifteen-minute interval resumes. Missing secrets fail the current run
immediately and therefore follow the same bounded retry path.

Before opening any IMAP account, the runner probes Ollama once and requires an
exact match for the configured model tag. An unreachable endpoint, timeout,
invalid model inventory, or missing exact model marks the systemd service as
failed. Systemd retries that failed run after one minute.

After a successful preflight, the per-account processes reuse that result rather
than downloading the same model inventory eleven times. If Ollama becomes
unreachable after the preflight, the current account stops after the first
failed request instead of retrying every message. No MOVE is attempted for that
message, and the failed service follows the same one-minute retry path from the
still-present source UID.

## Rollout

Keep `dryRun = true` and the timer disabled for the initial single-mailbox
trial. A dry run uses read-only IMAP selections, records no message content or
identity-bearing headers in the journal, and logs only generic account ids,
fixed labels, confidence, and hashed mailbox ids.

After reviewing the complete private and shared trial, set `dryRun = false` and
enable the timer. The Ollama base URL and exact model name remain explicit Nix
options; service startup fails closed when that model is not installed.
