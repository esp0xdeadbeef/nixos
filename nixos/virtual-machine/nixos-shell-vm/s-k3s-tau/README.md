# s-k3s-tau — k3s control plane (guest of s-tau)

Mesh address `100.64.0.21`; the public ingress on `s-delta` forwards 80/443 here.
API is dialled over the mesh only, at `https://100.64.0.21:6443`.

## Two files must exist on the host before the first boot

Both live in the guest's persistent disk on its host, `/persist/vm-persists/s-k3s-tau`,
and both are *seeded*, never generated at boot: the age recipient in `.sops.yaml`
is derived from the first, and the second is what `sops-install-secrets` reads
during activation.

```bash
# 1. SSH host key -- the sops age recipient is derived from this
ssh-keygen -t ed25519 -N '' -C s-k3s-tau-host -f ~/.config/s-k3s-tau/ssh_host_ed25519_key
nix run nixpkgs#ssh-to-age -- -i ~/.config/s-k3s-tau/ssh_host_ed25519_key.pub   # -> .sops.yaml anchor

# 2. age identity for sops-nix. NOT the ssh key: sops-nix reads this exact path,
#    and without it activation fails with
#    "cannot read keyfile '/persist/root/.config/sops/age/keys.txt'"
#    (the guest then comes up with no /run/secrets, so nebula-mesh restarts
#    forever and 100.64.0.21 never appears -- which looks like a k3s fault and
#    is not one).
nix run nixpkgs#ssh-to-age -- -private-key -i ~/.config/s-k3s-tau/ssh_host_ed25519_key \
  > identity.txt
install -d -m700 /persist/vm-persists/s-k3s-tau/root/.config/sops/age
install -m600 identity.txt /persist/vm-persists/s-k3s-tau/root/.config/sops/age/keys.txt
shred -u identity.txt
```

## Checking it

```bash
# from any mesh host
timeout 5 curl -k https://100.64.0.21:6443/version     # 401 Unauthorized == alive
vm-list | grep s-k3s-tau
sudo vm-exec s-k3s-tau sh -c 'ip -br a | grep 100.64; systemctl is-active k3s'
```

## The admin area and the per-client areas

`admin-app.nix` serves both surfaces of the autonomous-pentesting service:

| Host | Surface |
| --- | --- |
| `admin.<domain>` | the operator's area |
| `<client-id>.<domain>` | one client's own area |

Both point at one Service, because one application serves both; what separates
them is the `Host` the edge forwards. Client identifiers are created after this
is deployed, so the Ingress rule is a one-label wildcard (`*.<domain>`), which
Traefik's Ingress provider turns into a `HostRegexp`. Two consequences:

- The wildcard covers `admin` too. The application decides which surface a
  `Host` belongs to; a host that is neither answers 404.
- Every single-label name under a configured domain that resolves to the edge
  now reaches this application instead of Traefik's 404. Adding a hostname is
  not free any more.

Hostnames are still data: the Ingress is rendered at activation from
`web_domains` in SOPS into k3s's auto-deploy directory, by
`admin-app-ingress.service`, so no module holds a domain literal.

The edge needs no change for this. It already serves one certificate covering
each apex *and* its wildcard, and its catch-all vhost forwards an unknown
`Host` to the cluster unchanged (see `docs/dns01-multi-domain.md`).

### What serves it

The image comes from the `autonomous-pentesting-service` flake:
`packages.<system>.admin-image`. When that output exists it is imported into
this node's containerd on activation (`services.k3s.images`) and the workload
switches from the placeholder to it with no edit here. Until then the
deployment serves a placeholder page from `nginx:alpine` so the routing,
Service, and probes stay verifiable end to end.

The workload is pinned to this node, because a Nix-built image is imported
here and no registry carries its tag.

### Checking it

```bash
# the manifests k3s will apply
sudo cat /var/lib/rancher/k3s/server/manifests/admin-app-ingress.yaml
sudo kubectl -n admin get deploy,svc,ingress
curl -sSI https://admin.<domain>/        # 200: the placeholder today
curl -sSI https://<32-hex-id>.<domain>/  # the same service, same placeholder
curl -sSI https://unused-name.<domain>/  # also routed: the wildcard is one label wide
```
