# DNS maintenance profile: what runs itself, what we have to do

Short answer: the host is low maintenance, and what remains is *deliberately*
manual. Everything that has a clock belongs to knot; everything that changes the
identity is an operator action with an order that must not be improvised
(`docs/dns-requirements.md` R4, R7).

## Runs itself, needs nobody

| thing | why it needs no action | where |
| --- | --- | --- |
| zone rendering | the zones are rendered from the encrypted inventory at every `knot` start, so a `nixos-rebuild` is the only step after an inventory change | `render_zone.py`, `s-delta-render-dns-inventory` in the unit's `preStart` |
| signing and re-signing | knot sign with its own CSK and refreshes the RRSIGs on a timer (measured: `next signing at +13d`), re-signing after a reload, a key change or an NSEC3 salt change | `dnssec-signing: on`, `dnssec-policy: default` |
| SOA serial | knot owns it (`zonefile-load: difference-no-serial`, `journal-content: all`), so a provider-side serial cannot drag ours around | per-zone config emitted by `s-delta-render-knot-config` |
| keystore restore | extracted from SOPS on every start, before knot; idempotent, so a rebuilt or reinstalled host needs nothing memorised | `knot-keystore.service` |
| DS value | recomputed at boot from the key that is actually signing, so it can never be a stale copy | `knot-ds.service` → `/run/knot/ds.txt`, `s-delta-dns-ds` |
| zone transfer to the provider | AXFR is already open to exactly the provider's six addresses, so the joined-zone window needs no DNS change on our side | `transfer-peers` ACL from `dns_transfer_peers` |

## Recurring, cheap

1. **Provider drift.** While the delegation still points at the provider, our
   zones are a projection of the same data. `scripts/check-dns-inventory-drift.sh`
   renders the inventory and compares every RRset with the delegated servers in
   both directions; it needs no deploy and no secrets edit. Run it after any
   panel change and before a release. A failure means the inventory or the
   provider is wrong — never the served copy.
2. **TLSA pins on certificate rotation.** A `TLSA` record is a hash of the mail
   server's key. A renewal that keeps the key changes nothing; a renewal that
   rolls it makes the pin stale, and stale DANE breaks mail for validating
   senders. Recompute the pin and change the inventory *with* the certificate
   (`nixos/server/s-delta/domain-onboarding.md` has the command).
3. **Registrar renewals.** Domain and DNSSEC state at the registrar are outside
   this repository; the panel's auto-renew covers the first, nothing covers a
   silently withdrawn DS. `s-delta-dns-ds` is the value to compare against what
   the registry publishes.

## Deliberately manual (and why)

- **Key rollover.** `manual: on` means knot never invents or rolls a key. That is
  the point: an automatically rolled key produces a DNSKEY set the archive does
  not hold, and a DS nobody published — the exact failure recorded in
  `docs/dns-dnssec.md`. A rollover is: `keymgr` generate → re-archive
  `/var/lib/knot/keys` into `secrets/dns-keystore.tar.gz` → deploy → publish the
  new DS **after** the zone is served signed with it (R7).
- **The delegation window.** Moving the delegation to our DNS is one destructive
  panel step (delete the provider zone, join ours as a secondary), which takes
  the domain out of service until the transfer completes. That is an owner
  decision with a scheduled window, not something a cron job should discover
  (`docs/registrar-dnssec.md`, R3/R8).

## What does *not* need attention

No zone-file editing on the host (it is rendered), no journal cleanup (the
prestart clears it), no manual `keymgr ds` bookkeeping (the unit writes it), no
serial bumping, no re-signing after a restart, and no rebuild of anything after
a keystore restore — a fresh host converges from SOPS plus one `nixos-rebuild`.
