# Registrar DNSSEC: both offered paths are closed, as their own responses show

Two independent routes would let the world see a DNSSEC-signed zone without
moving the delegation. Their responses close both.

## 1. Enable DNSSEC on the provider's own zone

The page renders `DNSSEC status Niet actief` with a `DNSSEC inschakelen` button.
Clicking it produces no mutating request at all (only a re-fetch of the page) and
the status stays `Niet actief`:

    responses captured while clicking #<name>:
      GET  clientarea.php?action=domaindetails&...&a=ManageDNSSEC   200 (same page)
      (no POST)

## 2. Join the zone as a secondary pulling from our nameserver

This is the path our side is ready for: the NixOS side renders a knot ACL that
allows transfer for exactly the provider's nameservers —

    acl:
      - id: transfer-peers
        address: [ <ipv4>,<ipv4>,<ipv4>,
                   <ipv6>,<ipv6>,
                   <ipv6> ]
        action: transfer

The panel's "Add DNS Zone" (joined zone, `groupTableJoinedZones`) rejects it:

    POST ...loadData=addZoneJoinedForm&namespace=..._AddZoneJoinedForm
      -> {"data":{"status":"error","message":"The selected zone is already taken",
                  "htmlData":[],"refreshIds":[],"customParams":[]}}

"already taken" because the domain already has a zone in their DNS manager
(id 10104). A joined zone cannot coexist with it, so the join can only be made
after deleting that zone — which takes the domain's DNS out of service until the
transfer completes. That is a deliberate, destructive step on a working
delegation and was not taken without a decision.

## Consequence

Our zones are signed and validate against their own KSK (`drill ... -> Chase
successful`), and the provider's zone carries our A/AAAA/wildcard/MX data, but
the parent publishes no DS. The DNSSEC subtest therefore stays "insecure", which
costs score but breaks nothing: with no DS, resolvers treat the domain as
unsigned rather than bogus.

Publishing a DS for our key while the delegation still points at the provider
would turn the domain bogus, so the order is fixed: either the provider signs its
own zone, or its zone becomes a secondary of ours.
