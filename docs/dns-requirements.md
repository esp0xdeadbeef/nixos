# DNS requirements: minimal registrar, our DNS as the reference

What we want, stated as requirements rather than as a migration plan. The
migration steps fall out of these; the point of writing them down is that the
registrar is not ours, so every requirement here is bounded by what the panel
actually accepts (recorded with evidence where it refuses).

Vocabulary used consistently below:

- **registrar/panel** — the `.nl` registrar and its DNS service: the only
  interface to the parent zone (delegation, DS).
- **provider zone** — the zone data the registrar's DNS service hosts and
  signs today.
- **our DNS** — knot on `s-delta`.
- **inventory** — the record set we intend a zone to serve: the record set
  itself in `nixos/server/s-delta/domain-onboarding.md`, and the projection the
  knot copy is built from in the web repository (`config/dns-mirror.txt`).

## R1 — The delegation stays the registrar's

We do not register domains, do not run a registry, and do not attempt to change
the parent zone ourselves. Every change to who the world asks is made through
the panel, by a human decision, with the outage window named in advance.

*Acceptance:* no script, service or module in this or the web repository posts
delegation or DS changes without being invoked explicitly; nothing in the tree
assumes we can edit `.nl`.

## R2 — The registrar holds the minimum, and only the minimum

The panel holds exactly two things per domain:

1. the nameserver set of the delegation; and
2. the DNSSEC state (the DS / the signing arrangement).

No zone record — `A`, `AAAA`, `MX`, `TXT`, `CAA`, `TLSA`, `DKIM`, `NS` under an
owner — is authored by hand in the panel. Every one of them is a projection of
the inventory in this repository.

*Rationale:* a record typed into a panel is outside version control, has no
review, and is the drift that produced a refused delegation, an unpublished DS
and a mail zone with no mail host.

*Acceptance:* the panel's zone tables contain no record that the inventory does
not project, and any change to them is reproducible from a repository change.
Today this requirement is **not met**: the three hosted zones carry 9, 19 and 17
hand-entered records respectively.

## R3 — Our DNS is the reference; the provider is a servant of it

The authoritative copy of each zone's content and the DNSSEC identity belong to
our DNS. The provider's role is reduced to the two jobs R1 permits: answering
the delegation, and obtaining the zone from us — as a **joined (secondary) zone
pulled from our knot**, not as a second, independently maintained copy.

*Acceptance:* the zone file the world is served is byte-identical to ours for
every RRset, and the key that signs it is one whose private part is ours.

*Current state:* the opposite is true — the registrar's DNS service hosts, owns
and signs the zone;
our knot copies from it (`dnssec-signing: off`). R3 is **blocked**, not
abandoned: the panel refuses a joined zone while the domain already has one
(`"The selected zone is already taken"`, `docs/registrar-dnssec.md` §2), so the
transition requires deleting the provider zone first and accepting an outage
until the transfer completes. That decision is R8's, not an implementation
detail.

## R4 — Our DNS must be join-ready at all times

Because R3 can only be executed in one window, our side must be prepared before
that window opens:

1. knot serves each zone **signed**, from a keystore we hold (the archive in
   `secrets/` is that key material; `dnssec-signing: off` is a state of R3 being
   blocked, not a design);
2. AXFR is permitted to exactly the provider's transfer addresses
   (`dns_transfer_peers` / the `transfer-peers` ACL);
3. the zone files are generated from the inventory in this repository, not
   copied from the provider;
4. the DS for our KSK is produced by our own tooling, so step 3 of the migration
   is a copy of one line into the panel.

*Acceptance:* a dry run can show, without touching the panel, that
`dig AXFR <zone> @<our NS>` from a transfer peer returns our signed zone and
that `dnssec-dsfromkey -2 <our DNSKEY>` yields the DS we would submit.

## R5 — No divergence between what we intend and what is served

While R3 is blocked, the provider zone is authoritative and our knot is a copy.
In that state:

1. the inventory (`config/dns-mirror.txt`) is the declared record set, and the
   mirror refuses a harvest whose apex differs from it in **either** direction —
   a record the provider stopped serving, or one it started serving without an
   inventory entry;
2. a declared apex `TXT` set that lost its SPF record fails the mirror;
3. faults a healthy-looking zone can hide but the world cannot use — an `MX`
   target that is a `CNAME` or has no address, a nameserver set that is smaller
   than two or shares an address — are reported by the audit (`verify` in the web repository),
   not discovered later;
4. the copy is never edited in place: nothing rewrites a mirrored zone file.

*Acceptance:* both checks fail loudly on a hand-made change, and the failure
names the record and the file that disagrees.

## R6 — One inventory, one direction per side

There is exactly one place where a record is declared (the inventory), and each
side gets a projection of it: the provider zone is the projection the world
sees, the knot copy is the projection the mesh sees. When R3 lands, the
direction reverses for the provider (it pulls from us) and the mirror mechanism
is **removed**, not left behind as a second source.

*Acceptance:* no requirement in this document is satisfied by two mechanisms at
once; the tree contains no legacy path kept "for safety" after the migration.

## R7 — The DNSSEC chain is never broken in either direction

No DS is published for a key the delegation does not serve, and no zone is
signed by a key whose DS nobody publishes. The order is fixed:

1. the zone is served signed by the key we intend to keep;
2. the delegation reaches our DNS (R3);
3. only then is our DS submitted.

Un-signing a zone to "refresh" it is forbidden: withdrawing a DS turns the
domain insecure (or bogus) with no upside.

*Acceptance:* at every step of the migration, `dig +dnssec` at the delegated NS
and the published DS agree; a step that would break that pair is not executed.

## R8 — Registrar limitations are constraints, never worked around

Anything the panel cannot do is recorded with the exact request and response
(`docs/registrar-dnssec.md`, `docs/registrar-panel-blocker.md`) and becomes a
decision for the owner — including the destructive one: a joined zone requires
deleting the existing zone first, which removes the domain from DNS until the
transfer completes. We do not "make it work" with hand-edited records, a
temporary second zone, or a private workaround.

*Acceptance:* every blocked requirement in this document cites the panel
response that blocks it, and no unblocking step is taken without an explicit,
scheduled decision.

## R9 — The record set is declared, and deltas are explicit

Each hosted zone's record set is stated in this repository and matches what the
runbook (`nixos/server/s-delta/domain-onboarding.md`) describes. Zones that
intentionally differ are recorded as deltas with a reason, not as omissions.

*Known delta:* zone 1 of `dns_zones` is web only — no `MX`, no SPF, no `CAA`, no
DMARC/DKIM — while zones 2 and 3 publish mail, SPF, DMARC, DKIM and `CAA`.

*Acceptance:* adding a record is one inventory change plus, in the R5 state, the
matching provider projection; a zone that differs from the others says so in the
inventory's own comments.

## Gap summary

| requirement | state | what closes it |
| --- | --- | --- |
| R1 delegation is the registrar's | met | — |
| R2 panel holds only NS + DNSSEC | **not met** | joined zone (R3), which removes the record set from the panel |
| R3 our DNS is the reference | **blocked** | owner decision + outage window: delete provider zone, join, then DS |
| R4 our DNS is join-ready | **not met** | knot signing from our keystore, AXFR to the transfer peers, repo-authored zone files, DS output |
| R5 no divergence in the copy | met by checks | mirror apex contract + audit (this change) |
| R6 one inventory, one direction | met for the copy; migration owed | remove the mirror when R3 lands |
| R7 DNSSEC chain never broken | met today (provider signs, DS published) | order kept during R3 |
| R8 limitations recorded | met | the two registrar docs |
| R9 record set declared, deltas explicit | **partly** | inventory documents the web-only delta; the two MX faults are provider-side |
