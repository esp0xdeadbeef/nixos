# DNSSEC on our own nameserver

State: **signed, self-consistent, and join-ready** — every zone `s-delta` serves
is signed from the keystore in SOPS with one CSK per zone, and the DS our own
tooling prints matches what an independent implementation derives from the
DNSKEY the server actually answers with.

Requirements this satisfies (`docs/dns-requirements.md`): R4.1 (signed from a
keystore we hold), R4.2 (AXFR open to the provider's transfer peers), R4.4 (the
DS comes from our tooling). R3 is still blocked at the registrar, so nothing in
the world asks us yet.

## How it is put together

- **One keystore**, `secrets/dns-keystore.tar.gz` (binary, SOPS). The archive is
  laid out exactly as knot expects its KASP directory, because knot derives the
  PEM location from it and ignores `keystore.config` when `keymgr` writes keys:

      data.mdb            # KASP database (LMDB)
      lock.mdb
      keys/<keyid>.pem    # one PKCS#8 private key per zone

  It is restored before `knot` starts into `/var/lib/knot/keys` (the `keys`
  subdirectory of `database.storage: /var/lib/knot`, which impermanence keeps).
  Extracting it anywhere else, or restoring only the `.pem` files, gives a
  keystore knot cannot use.

- **One key per zone**, `policy: default` with `single-type-signing: on` and
  `manual: on`. Manual is the important half: with automatic key management knot
  generates and rolls keys behind our back, which produced a DNSKEY set
  containing a KSK the zone never published while another key did the signing —
  a DS derived from that state cannot be right. A key is added by `keymgr` into
  the archive, never at boot.

- **Staged zone data only.** Zone files are staged with every `RRSIG`/`DNSKEY`/
  `NSEC*` record stripped and served with `dnssec-signing: on`,
  `zonefile-sync: -1` (the signed zone is never written back and re-loaded),
  `zonefile-load: difference-no-serial` and `journal-content: all`. Serving
  pre-signed files instead means knot publishes whatever keys those files carry
  instead of the keys it holds.

- **The identity was replaced on purpose.** The archived keys from the earlier
  attempt (`2207`, `24948`) are unreadable to knot 3.6 — `failed to load private
  key` even with the file names and directory layout knot itself writes — and
  they were never published in a DS, so they were replaced rather than kept.
  Their DS values in the git history are dead.

## Publishable DS records

Produced from the keystore itself, so they describe the key that is signing:

    s-delta-dns-ds                      # or: --conf /run/knot/knot.conf
    ;; <zone>
    <zone>. DS <tag> 13 2 <sha256-hex>

Verified against an independent derivation from the DNSKEY the server serves
(`dnssec-dsfromkey -2`, BIND 9.20) for all three zones: identical tags and
digests. The absolute values are deliberately not written down here — the
keystore is the source of truth, and a DS copied into a document goes stale the
moment a key is replaced.

## Verification, in one command each

    # what the server answers with, signed
    kdig +dnssec A <zone> @<our address> | grep -c RRSIG

    # the zone a transfer peer would pull (this is what a joined zone gets)
    kdig +tcp AXFR <zone> @<our address> | grep -c RRSIG

    # the DS to submit, derived from that same keystore
    s-delta-dns-ds

If `knotd` logs `failed to initialize signing context (not exists)` the KASP
database is not where the config says it is (`database.storage` +
`<storage>/keys`); if it logs `no keys are available` the zone has no key in the
archived keystore, and `keymgr -c /run/knot/knot.conf <zone> generate
algorithm=ECDSAP256SHA256 ksk=yes zsk=yes` adds one (then re-archive the
keystore from `/var/lib/knot/keys`).

Remaining gate, outside this host: the parent zone publishes no DS and the
delegation is not ours, so resolvers treat these domains as unsigned until the
joined zone exists (`docs/registrar-dnssec.md`, R3/R8 of
`docs/dns-requirements.md`).
