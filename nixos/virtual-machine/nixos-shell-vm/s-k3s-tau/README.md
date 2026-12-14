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

## The admin area, the per-client areas, and Authentik

The service deployment lives in the private
`esp0xdeadbeef/autonomous-pentesting-service` repository. It is not a Nix flake
input here: this guest has an `autopersist-sync` service/timer that clones or
updates that repository at runtime with a SOPS-supplied read-only GitHub
deploy key (the same runtime-sync pattern as `www` on `s-gamma`), then runs the
checkout's own
`deploy/sync-runtime.sh`. The checkout is kept at
`/persist/srv/autopersist/source`, image-build state at
`/persist/srv/autopersist/state`, and `web_domains` plus the Authentik/admin-app
secret paths are passed in by this host's SOPS declarations.

`deploy/sync-runtime.sh` owns the deployment logic:

- renders the Authentik workload, Secret, blueprint ConfigMap and canonical
  `auth.<domain>` Ingress into `/var/lib/rancher/k3s/server/manifests/`;
- renders the admin-app Deployment, Service, PVC, Secret and wildcard
  `<domain>` Ingress;
- builds `admin-image` from the checkout with Nix, imports it into this node's
  containerd with `k3s ctr images import`, and updates the Deployment's
  checkout-revision annotation so a new revision rolls the pod.

The admin area serves both surfaces of the autonomous-pentesting service:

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

Hostnames remain data: the Ingress files are rendered from `web_domains` in
SOPS, so no repository holds a domain literal for this host.

The edge needs no change for this. It already serves one certificate covering
each apex *and* its wildcard, and its catch-all vhost forwards an unknown
`Host` to the cluster unchanged (see `docs/dns01-multi-domain.md`).

### Authentication

Both surfaces authenticate through **Authentik**, served at the single canonical
`auth.<primary-domain>` host (the first domain in `web_domains`). Every
configured admin/client hostname redirects to that one issuer, so there is one
Authentik session cookie instead of one per apex. The application stores no
password, TOTP seed, or local login form.

The Authentik blueprint in the service repository's
`deploy/render-authentik-manifests.sh` declares:

- the confidential OIDC provider/application `admin-app` with PKCE on the
  canonical `https://auth.<primary-domain>/application/o/admin-app/` issuer, and
  exactly the `admin.<domain>` and `<client-id>.<domain>` redirect URIs for
  each configured web domain;
- a password + TOTP authentication flow that forces TOTP enrolment on first
  sign-in and validates TOTP again after enrolment so `amr` contains both `pwd`
  and `mfa`; the Authentik admin UI uses the same TOTP requirement;
- group `autopersist-clients` and service account `admin-app-sync` with only
  the user/session permissions the admin-app needs to provision and revoke
  client accounts;
- direct authority mapping: `admin.<domain>` requires group
  `authentik Admins`; `<client-id>.<domain>` requires username equal to the
  host's client id and group `autopersist-clients`.

The Authentik database is PostgreSQL 16 on a local-path PVC, with server and
worker pinned to `s-k3s-tau`. A daily CronJob writes a compressed `pg_dump` to
the `authentik-backup` PVC; `docs/backup.md` covers the persisted copy and
restore path. All Authentik/admin-app secrets live in
`secrets/k3s-cluster.yaml` (and the GitHub deploy key in
`secrets/s-k3s-tau.yaml`) and are handed to the runtime sync as files; they are
never embedded in Nix expressions or command-line arguments.

The Authentik Ingress carries `traefik.ingress.kubernetes.io/router.priority:
"100"` while the admin-app wildcard carries `"10"`, so the exact
`auth.<domain>` host wins over the one-label `HostRegexp` generated for
`*.<domain>`.

### Checking it

```bash
# the manifests k3s will apply
sudo cat /var/lib/rancher/k3s/server/manifests/admin-app-ingress.yaml
sudo cat /var/lib/rancher/k3s/server/manifests/authentik-ingress.yaml
sudo kubectl -n admin get deploy,svc,ingress
sudo kubectl -n authentik get deploy,statefulset,svc,ingress,pvc
sudo kubectl -n authentik get cronjob
# Authentik is ready when the server probe and the public host answer, and the
# custom blueprint has applied without error.
curl -sS  https://auth.<primary-domain>/-/health/ready/
curl -sSI https://auth.<primary-domain>/application/o/admin-app/.well-known/openid-configuration
sudo kubectl -n authentik logs deploy/authentik-worker | tail -50
# Unauthenticated admin/client requests redirect to Authentik; healthz stays 200.
curl -sSI https://admin.<domain>/
curl -sSI https://<32-hex-id>.<domain>/
curl -sS  https://admin.<domain>/healthz   # 200 ok
```
