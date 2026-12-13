# DNSSEC on our own nameserver

State: **signed, self-consistent, and validating** — verified with an independent
validator rather than by comparing numbers by hand.

    drill -S -k <published KSK> <zone> A @127.0.0.1
      |---<zone>. (DNSKEY keytag: 2207 alg: 13 flags: 257)
      ;; Chase successful

      |---<zone>. (DNSKEY keytag: 24948 alg: 13 flags: 257)
      ;; Chase successful

What was wrong before, and why it is fixed:

- the zones were served from *pre-signed* files, so knot published whatever keys
  those files carried instead of the keys it held in its keystore;
- the KSK/ZSK split left one pair in "published" state and signed with another,
  which made the DNSKEY rrset signed by a key the zone did not publish;
- and the keystore state lives in an LMDB (`data.mdb`) that survived deleting
  the `.pem` files, so stale key state kept coming back.

The configuration now uses **one signing key per zone** (`single-type-signing`),
a single keystore on the root filesystem (`/persist` cannot hold the LMDB lock —
signing fails there with `operation not permitted`), staged zone data with every
`RRSIG`/`DNSKEY`/`NSEC*` record stripped, and `zonefile-sync: -1` per zone so the
signed zone is never written back and re-loaded.

Publishable DS records, derived with the RFC 4034 keytag algorithm from the key
the server actually serves (the tag matters: an odd-length RDATA key must be
summed with the trailing byte as a half-word, or the tag comes out wrong):

    zone 1 (first entry of dns_zones): DS 2207 13 2 37631e00…  / DS 2207 13 4 95405c34…
    zone 2 (second entry):             DS 24948 13 2 d245ff11… / DS 24948 13 4 ab6ac5be…

Verification for any future change, in one command:

    ID=$(keymgr -c /run/knot/knot.conf <zone> list | awk '{print $1; exit}')
    keymgr -c /run/knot/knot.conf <zone> dnskey "$ID" | awk '{print $1, 3600, "IN", $2, $3, $4, $5, $6}' > /tmp/ksk.zone
    drill -S -k /tmp/ksk.zone <zone> A @127.0.0.1          # expect "Chase successful"

Remaining gate, outside this host: the parent zone publishes no DS, so resolvers
treat these domains as unsigned. Publishing the DS above at the registrar puts the
signed chain in force; the zone side is ready for it.
