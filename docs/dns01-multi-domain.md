# Issuing one certificate for several domains

The edge serves every hostname from a single certificate, because a wildcard
never covers a bare name and two vhosts with two certificates is how the edge
went down: an `include` that preceded the file it included, and a key nginx
could not read. One certificate, one catch-all vhost.

Issue it for the apexes *and* their wildcards in a single run, so the names are
all present at the same moment:

```bash
authority=$(dig +short NS example-a.test | head -1)   # never a hardcoded resolver
lego run --path /var/lib/acme/wild \
  --accept-tos --dns manual --dns.resolvers "$authority":53 \
  --domains example-a.test --domains '*.example-a.test' \
  --domains example-b.test --domains '*.example-b.test'
```

lego prints one challenge at a time (`_acme-challenge.<domain>` TXT) and waits
for Enter; publish each value in the zone, press Enter, and it moves on. Two
values coexist under the same owner name for the apex and its wildcard, so add
records rather than replacing them.

Install what it wrote, owned by the user nginx runs as:

```bash
C=/var/lib/acme/wild/certificates
install -m644 -o nginx -g nginx "$C/example-a.test.crt" /var/lib/acme/ingress/fullchain.pem
install -m600 -o nginx -g nginx "$C/example-a.test.key" /var/lib/acme/ingress/key.pem
systemctl reload nginx
```

Verified after this run: every apex and every wildcard name validated, apexes
answered from the cluster, unknown names under a covered wildcard answered 404
from Traefik, and a name outside the certificate failed at the handshake.

BLOCKED (remaining, tracked): the cluster still publishes one domain's Ingress
hosts, so the second apex reaches the edge but has no route. Adding it is an
edit to the guest's web module plus a rebuild of the k3s node, not an edge
change.
