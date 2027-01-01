# Mail delivery from the cluster, and what still refuses

Path: client -> edge (TLS ends there) -> cluster postfix -> s-gamma relay -> internet.
The cluster nodes cannot deliver directly: SMTP egress from the cluster is
rejected by host firewall rules except to the s-gamma relay on that cluster's
Nebula overlay, and their IPv6 egress has no reverse name, so s-gamma relays.
The relay is the existing s-gamma Postfix listener on port `2525`; it is
firewalled to the overlay interfaces only, accepts only the k3s server node
addresses, and has no s-delta fallback. If the relay is unavailable the cluster
Postfix queues mail (fail closed) instead of dialling out directly or using
s-delta.

Result of a real send to an external mailbox, envelope from the domain whose
public parent zone carries `v=spf1 mx -all` and whose `mx` resolves to this edge:

    status=sent (250 2.0.0 OK ... - gsmtp)     queue empty afterwards

The same send from the other hosted domain is refused by the receiver:

    550-5.7.26 Your email has been blocked because the sender is unauthenticated.
    550-5.7.26 DKIM = did not pass
    550-5.7.26 SPF [<domain>] with ip: [<edge>] = did not pass

That is not a fault in this stack: SPF and DKIM are published in the *parent*
zone, and that zone is still served by the old provider. One of the hosted
domains happens to have an SPF record there that authorises the edge; the others
do not, so no message from them can authenticate until the delegation moves to
our own nameservers (or DS/NS is published by the registrar). Restoring those
records in the old provider's zone is exactly what must not be done.

## Delivery queue inspection (2026-12-25)

Checking the testing relay queue with `postqueue -p` showed old notifications
stuck with `Host or domain name not found ... type=MX`, caused by two
independent DNS faults: CoreDNS forwarded through the node stub while the node
resolved to CoreDNS, and Knot on s-delta bound the wildcard `0.0.0.0:53` so it
captured `127.0.0.53` and prevented systemd-resolved's stub from starting.
CoreDNS now forwards to explicit public resolvers and Knot binds only the public
interface addresses. The mail pod also needed the rspamd user/group in its image
and local hosted-domain delivery must be routed through the in-cluster mail
service and the relay path is s-gamma only; the s-delta relay was removed so
it cannot be used as a fallback.
