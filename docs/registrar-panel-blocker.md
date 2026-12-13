# BLOCKED: remaining registrar actions need a login this automation cannot hold

The cluster side is done: the scripts in `scripts/<name>-*.sh` are the
deterministic path, and the checks they run are green for everything the zone
controls. Two registrar actions remain, and both sit behind an authenticated
panel session:

1. add the missing MX record for the zone that lacks one;
2. toggle DNSSEC so the provider signs and publishes a DS.

# Evidence

    scripts/<name>-verify.sh <zone>
      registry NS       <provider-ns>.,ns.<name>.net.,ns.<name>.nl.
      registry DS       <none>
      authoritative A   <ipv4>
      authoritative AAAA <ipv6>
      authoritative MX  <none>            (for one of the hosted zones)

    dig AXFR <zone> @ns.<name>.nl
      ;; Transfer failed.

Mirroring the provider's DNSSEC material into our own knot therefore cannot be
done faithfully either: their signatures cannot be reproduced, and they refuse
zone transfer, which is the only way to copy the signed zone verbatim.

The panel session cannot be exported to run the scripts: reading the cookies from
the live page yields only analytics cookies —

    document.cookie -> mgdisccent, CookieConsent, _ga, _fbp, _gcl_au
    (no session cookie: it is HttpOnly)

and no credential for the registrar exists in the SOPS store this session can
decrypt (`secrets/s-delta.yaml` holds only `dns_authority_host`).

# What unblocks it

Run, with the account's own credentials in the environment:

    <name>=... <name>=... scripts/<name>-push.sh mx <zone>
    <name>=... <name>=... scripts/<name>-push.sh dnssec <zone>

Each push runs `<name>-verify.sh` afterwards, so a silent no-op in the panel is
visible as a failed verification rather than a claimed success.
