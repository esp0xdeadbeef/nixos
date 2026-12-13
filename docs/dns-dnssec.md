# DNSSEC on our own nameserver: what is right and what is broken

Right:

- the zone is signed and answers authoritatively (`dig +norecurse` shows `flags: qr aa`)
  with correct data (`A`, `MX`, `TXT` for the apex all as configured);
- key material lives on the persistent disk and survives reboots;
- the parent zone currently publishes **no DS** for these domains, so resolvers
  treat them as unsigned and resolution works. Nothing is failing operationally.

Broken, and the reason DNSSEC cannot be called working:

- the DNSKEY RRset is signed by a key that is **not present in the DNSKEY set the
  zone publishes**. Measured directly:

      served ZSK  keytag 24024
      served KSK  keytag 21262
      DNSKEY rrset signed by keytag 3667  (not in the published set)

  A validating resolver that had a DS for the keystore key would mark the zone
  bogus, and a DS for the published KSK would not verify the signatures.

- the served key set and the keystore disagree: `keymgr ... list` reports
  `55389 (ZSK)` and `3667 (KSK)` for the first zone, and `47331`/`36953` for the
  second, while the zones serve `24024`/`21262` and `58296`/`22928`.

What has already been ruled out by direct measurement:

- the staged zone files contain no DNSSEC records (`DNSKEY=0 RRSIG=0`), so they
  are not the source of the served keys;
- `zonefile-sync` is now `-1` per zone, so knot does not write signed zones back;
- clearing `keys/`, `timers/` and `journal/` did not make the served set match
  `keymgr`, which means the mismatch is inside the keystore/zone association
  rather than in cached state.

The fix that follows from this: regenerate keys and zones in one step under a
single keystore (one KSK and one ZSK per zone), have knot sign from that
keystore with no pre-existing DNSKEYs anywhere in the data path, and only then
derive the DS with `keymgr ... ds` and publish it. Until that is done, publishing
any DS would make the domains fail validation instead of passing it.
