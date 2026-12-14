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

The image is supplied by `local.adminApp`, not by a flake input. The
application repository is private, and `profiles/nixos/nix/flake-inputs.nix`
puts every input into `nix.registry` and `nix.nixPath` on every host, so a
private input makes each host's evaluation fetch it anonymously and fail on the
first `nixos-rebuild`. Deliver the image one of these two ways instead:

- **pull by digest** — publish it to a registry, set `local.adminApp.image` to
  `registry/name@sha256:...` and provide a pull secret; leave `imagePackage`
  null. Preferred: nothing about a host's evaluation depends on having
  credentials.
- **import a Nix-built image** — set `imagePackage` (imported into this node's
  containerd via `services.k3s.images`) plus `imageName`/`imageTag`, because a
  derivation's output path does not reveal its image reference.

Until one of those is done the deployment serves a placeholder from
`nginx:alpine`, so the routing, Service and probes stay verifiable end to end.

That is the state today: the application repository publishes no
`packages.<system>.admin-image` yet (its flake exposes formatting and a shell
only, because the URS is its only baseline), so `https://admin.<domain>/`
answers the placeholder's 404 while `/healthz` answers `200 ok`. The hostname is
routed correctly — TLS terminates at the edge, Traefik matches the one-label
wildcard Ingress, the Service reaches the pod — there is simply no application
to serve. Loading the real service is therefore a change in the application
repository (publish `admin-image`) plus one option here (`imagePackage` with
`nodeName`, or `image` pinned by digest), not an edge or DNS change.

Nothing is pinned by default: a pulled image schedules on either cluster node,
and the placeholder is an ordinary public image so it does too. The pin exists
only for the import route (`nodeName`), because `services.k3s.images` puts the
image in one node's containerd and nowhere else -- `imagePackage` without
`nodeName` is refused rather than left to fail as an image pull.

### Checking it

```bash
# the manifests k3s will apply
sudo cat /var/lib/rancher/k3s/server/manifests/admin-app-ingress.yaml
sudo kubectl -n admin get deploy,svc,ingress
# Until an image is supplied every path answers 404, including the ones that
# will later serve real surfaces: an unbuilt service looks like an unused
# hostname. 200 from /healthz is the probe, and the only path that says yes.
curl -sSI https://admin.<domain>/        # 404
curl -sSI https://<32-hex-id>.<domain>/  # 404 -- routed, but nothing there yet
curl -sSI https://unused-name.<domain>/  # 404 -- also routed: the wildcard is one label wide
curl -sS  https://admin.<domain>/healthz # 200 ok
```
