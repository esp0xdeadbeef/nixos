# HAT residual: IPv6 default and Tang

The remote HAT now boots cobalt/neon and passes core reachability, tenant
gateway, DNS and HTTPS. The remaining cobalt/neon client result is:

    FAIL: ipv6-default, tang-dns, tang, tang-dns6, tang6

`ipv6-default` is NO-IPV6-DEFAULT: the model deliberately publishes no IPv6
default route for the access WAN. `tang*` probes are dropped upstream by the
access-node firewall, outside the HAT fixture. Making the HAT pass here would
contradict the model contract; fixing Tang requires an upstream access-node
firewall change. This record is the external blocker, not a HAT runner issue.
