# internet.nl: what we control, and what the registry controls

Current score: **66%** (was 51%), measured twice in the browser.

Passing now: HTTPS entirely (available, redirect, HSTS `max-age=63072000`,
TLS versions/ciphers/order, key exchange, certificate chain, name, signature),
`X-Frame-Options`, `X-Content-Type-Options`, `security.txt`, and the IPv6
*nameserver* subtests (two NS with AAAA, both reachable over IPv6).

Our zones are validated by `scripts/check-dns-invariants.sh`, which encodes every
invariant that has actually broken on this host:

    ./scripts/check-dns-invariants.sh <edge-ip> <zone> [<zone> ...]
    RESULT: OK — every checked invariant holds

It caught two real faults that had gone unnoticed: only one NS record was
published per zone, and one zone's MX pointed at a CNAME.

The remaining score gap is one record class: the `DS`. Its home is the parent
zone, and the parent still delegates elsewhere. Probes, verbatim:

    dig NS <zone> @ns1.dns.nl +norecurse
      -> <provider-ns>. ns.<name>.nl. ns.<name>.net.

    dig DS <zone> @ns1.dns.nl +norecurse
      -> (no DS records)

    drill -S -k <published CSK> <zone> A @127.0.0.1        # against our knot
      -> |---<zone>. (DNSKEY keytag: 2207 alg: 13 flags: 257)
         ;; Chase successful

Why the delegation is refused, and what was done about it: IANA's authoritative
nameserver requirements — which the registry enforces — state that the hosts in a
delegation "must not resolve to the same IP address". Both nameservers resolved
to one address, which is the fault that produced

    "De wijziging van de nameservers is geweigerd door de registry."

Fixed on our side: a second routed IPv6 address was added and the zone now
publishes `ns1` with IPv4 + one IPv6 and `ns2` with its own IPv6, so the two
hosts resolve to different addresses and the checker confirms "NS addresses
distinct". The registrar's glue table, however, would not accept the replacement
row: the add form returned a loading state with no row created and no error text,
and the nameserver change was rejected again on resubmission.

Publishing a DS now would be actively harmful: with the delegation still
elsewhere, a DS for our key would make the domain *bogus* instead of merely
unsigned. The order must be delegation first, then DS.

For the same reason the box is recoverable without holding the signing identity:
the keystore lives in SOPS (`secrets/dns-keystore.tar.gz`) and a unit restores it
before knot starts — verified by deleting the keystore and seeing the same key
tags come back (2207 / 24948).
