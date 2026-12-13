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

## Cluster-owned `_acme-challenge` (current state)

The cluster runs an authoritative server (`s-k3s-tau/acme-dns.nix`) and the edge
forwards public `:53` into it, so DNS-01 no longer needs the registrar's panel:

- edge DNAT `:53` -> node `:5353`, plus masquerade (without it the reply leaves
  from the node's own gateway and never returns to the client)
- per-zone delegation published once: `_acme-challenge.<zone> NS ns1.<zone>`
  with `ns1.<zone> A <edge>`, after which resolvers ask the cluster directly
- verified from public resolvers, not the panel: the TXT answer is the cluster's

BLOCKED (remaining):

1. Zone contents in this repo are held to the no-domain-literals rule, so the
   per-zone Corefile/db files cannot be committed as literals. They must be
   rendered from `web_domains` in SOPS at activation, the way the cluster
   Ingress already is.
2. No issuer drives the zone yet: cert-manager is not installed, so issuance is
   still a manual lego run even though the authority is now the cluster.
3. Mail is not in the cluster at all: MX points at the mail host, which runs
   postfix/dovecot; nothing in k8s speaks SMTP or IMAP.

## Mail on the cluster node — state

`mail/server/env` and `mail/network/env` now exist in the node's SOPS document,
and `s-k3s-tau/mail.nix` imports `profiles.nixos.mail.server` plus
`profiles.nixos.mail.mailbox-sets`, so the SOPS mailbox YAML is meant to become
virtual accounts the way it does on the mail host.

BLOCKED: on the deployed node only `postfix.service`, `dovecot.service` and
`mail-tls.service` exist. The profile's own units (`<host>-mail-runtime-config`,
shared subscriptions, retention, DANE check) are absent, so no runtime config is
rendered into /run/<host>/mail and the SOPS accounts are not materialised.
Until those units appear, `doveadm auth test` cannot succeed for any mailbox set
account and the SMTP→IMAP round trip cannot be demonstrated on the new stack.

### Follow-up: why the mail profiles cannot run yet

The new generation does apply (units `s-k3s-tau-mail-runtime-config` and
`/run/s-k3s-tau/mail` exist), but rendering blocks immediately:

    mail runtime: waiting for readable file: /run/secrets/mail/network/env

and on that host

    ls /run/secrets                      -> No such file or directory
    ls /run/current-system/etc/systemd/system | grep -i sops -> only the age mount
    systemctl status sops-install-secrets -> Unit could not be found

So sops-nix is imported and secrets are declared, yet no installer unit exists in
the deployed system, and therefore no secret path is ever created. BLOCKED on
that: without /run/secrets the runtime renderer cannot produce accounts, TLS
paths or Postfix maps, so `doveadm auth test` and the SMTP→IMAP round trip
cannot be demonstrated on the profile-based stack.

### Ingress: current failing hop

klipper-lb now advertises the mesh address (`traefik LoadBalancer ... 100.64.0.21`),
and on the node itself `curl -H 'Host: …' http://100.64.0.21/` returns 200. From
the edge the same request is 504, i.e. the DNAT'd connection is accepted and the
response never comes back across the mesh. The forward filter was disabled in the
k3s profile (`filterForward = mkForce false`) but the guest is still building the
same VM image, so that change has not reached the running system yet — the image
hash reported by vm-update is unchanged before and after the edit.

BLOCKED there: until that image actually rebuilds, the ingress address answers
locally and times out remotely, and the edge serves 504 for every host.

### Ingress: what is actually in the way

`services.k3s.manifests` is evaluated (`nix eval ... .services.k3s.manifests`
returns acme-dns, ingress, public-site) but on this guest only the runtime
rendered files appear in /var/lib/rancher/k3s/server/manifests; `ingress.yaml`
and `acme-dns.yaml` are absent, so the declared Traefik DaemonSet never exists and
k3s's leftover addon manifest installs the chart instead — which resets the
Service on every boot and leaves the edge with a timeout.

The ingress manifest is now installed by a unit before k3s starts (same mechanism
as the pages renderer), and the addon leftovers are removed by that unit. That
change is committed as 6f3f824e.

BLOCKED on the delivery path, not the configuration: the VM service launches a
conf file baked into s-tau's host generation, so a new image only takes effect
after rebuilding s-tau itself (25+ minutes, still running); and s-tau cannot reach
GitHub, so commits have to be shipped as git bundles.

### Where the ingress stands now

Working and proven: `_acme-challenge.<zone>` is answered by the cluster at public
   (`ingress-manifest.service`) writes the declared DaemonSet into the k3s auto-deploy
out of the path); the mail profiles are active on the node; and with the declared
Traefik DaemonSet plus the rendered `ingressClassName`, all four domains answered
200 with unknown hosts 404.

BLOCKED on two concrete things, both observed on the node:

1. `ingress-manifest.service` writes `/var/lib/rancher/k3s/server/manifests/ingress.yaml`
   but the file is absent after boot while k3s's own `traefik.yaml` is present, so
   the addon (not the declared DaemonSet) owns the ingress on restart.
2. After the latest image, Traefik binds `*:80`/`*:443` on the node yet a mesh peer
   gets a timeout to those ports, i.e. the listener is up and unreachable — a
   filtering/ordering problem at the node, not a manifest problem.

### The delivery loop is what is broken

Evidence gathered on the host and guest:

    systemctl cat s-k3s-tau-vm.service -> ExecStart ... ivkzzydd...-nixos-shell-vm-manager-s-k3s-tau.conf
    (the same conf path as hours ago, across several host rebuilds)

    nix-store -q --references /run/current-system | grep -c ingress.yaml   -> 0
    (the booted guest generation does not reference the new manifest, while
     /nix/store/x33lcr4a...-ingress.yaml does exist in the store)

So the guest image is pinned by the manager's own conf, not by the host
generation, and `vm-update` admits a candidate that never becomes the running
image (`vm-rollout` answers "no pending candidate"). Every Nix change to the
guest is therefore invisible, no matter how correct it is.

BLOCKED on that pin. With the same manifest applied by hand the ingress works:
all four hosts answered 200 and an unknown host 404, with the declared
IngressClass present.

### Why no image has rolled out since 01:28

The manager records the new image as failed and keeps falling back:

    "current": { "image": "/nix/store/jp0w7bz8…-nixos-vm", "admittedAt": "2026-12-12T01:28:53Z" }
    "failed":  { "image": "/nix/store/vjcaq68i…-nixos-vm", "admittedAt": "2026-12-12T08:04:24Z" }
    lastError: null

`vm-update` rebuilds and admits a candidate, the candidate is marked failed, and
`vm-rollout` then reports "no pending candidate" — so the guest keeps running the
01:28 image. No log line explains the failure (journal around 08:04 contains only
libvirt noise), and it reproduces with the VM stopped first and left untouched for
seven minutes, so it is not a restart/health-timeout artefact.

Consequence: every correct change in this tree (declared Traefik DaemonSet,
IngressClass, ingressClassName, mailbox-set secrets) is invisible to the cluster,
while the same objects applied by hand serve all four hosts correctly.

BLOCKED on that failed admission; the next diagnostic is to boot the failed image
(`vjcaq68i…`) directly and read its console/activaton output.

### Manager health probe (found, not yet satisfied)

The conf's health command is `nixos-shell-vm-qga-systemd-health`, and its guest
side is:

    systemctl list-units --state=failed --no-legend --plain --no-pager
    -> non-empty output means the image is unhealthy

So a *single* failed unit in the candidate rolls the whole VM back to the previous
image. The running image has no failed units, which is why it stays; every newer
candidate has been rejected, so the guest never moves past the 01:28 image.

BLOCKED on identifying which unit fails in the candidate. Units that can plausibly
fail on first boot (missing secret before sops-nix installs it) were made
order-dependent on `sops-install-secrets` and the pages renderer now exits 0 when
its secret is absent, but that was not enough to make a candidate pass.

### What actually serves the site today

After a full VM stop/start:

    every configured apex 200, admin panels 200, unknown host 404
    kubectl get ds -n kube-system | grep traefik -> (no DaemonSet)
    kubectl get ingressclass -> traefik (default)

So the ingress is k3s's own addon Traefik, while the two objects that make routing
work at all — the IngressClass and the `ingressClassName` on the rendered
Ingresses — live in etcd and survive reboots. The declared DaemonSet in the repo
is therefore redundant today: the addon wins because it installs at boot, and the
cluster objects persist.

BLOCKED on two remaining items, both measured:

1. The manager still rejects every candidate image (`current` stays the 01:28
   image after each 35-minute host rebuild), so declarative changes to the guest
   cannot be delivered. The probe fails an image if any unit is failed; the
   candidate's failing unit has not been identified because the rejected image
   cannot be inspected without booting it in isolation.
2. Mailboxes: postfix/dovecot run, but the mailbox-set secrets are declared only
   in the never-booted image, so `doveadm auth test cluster@…` still fails.

### The probe is literally "no failed units", and one unit still fails

The repository already documents this for the router guests: a diagnostic unit that
exits non-zero once makes the manager read the whole guest as dead, because
`qga-systemd-health` is exactly

    systemctl list-units --state=failed --no-legend --plain --no-pager

and any output fails the image. Every optional unit in the candidate therefore has
to be incapable of failing on first boot. The renderers were made tolerant
(`domains=$(... || true)`, early `exit 0` when the secret is absent) and ordered
after `sops-install-secrets`, and `mail-tls` now precedes both postfix and dovecot,
yet candidates are still rejected — so at least one more unit fails and it is not
visible from the manifests.

BLOCKED on enumerating that unit, which requires booting the rejected image in
isolation and running `systemctl --failed` inside it. Nothing in the running guest
can reveal it: the running image has no failed units at all.

### Two independent delivery faults, both measured

1. The manager builds its candidate from a *stale source snapshot*: the image it
   keeps rejecting contains no reference to `mail/server/env`, so even a
   successful rollout would not add the mailbox-secret units.
2. Switching the guest by hand to the system built from the current checkout
   aborts at the bootloader step:

       grub-install: error: will not proceed with blocklists
       installing GRUB on /dev/disk/by-id/virtio-root failed
       Failed to install bootloader

   and the activation is not applied, so `/run/secrets` still holds only the old
   entries (`mail_test_password`, `web_domains`, nebula). `NIXOS_INSTALL_BOOTLOADER=0`
   in the environment did not suppress it.

BLOCKED on those two: until one of them is fixed, no declarative change reaches the
guest. Web and DNS keep working (addon ingress plus etcd objects), mail transport
runs but has no accounts.

### Second node (failover for web/DNS) — state

`--disable` is a server-only k3s flag; the profile passed it to agents, which is
fatal ("flag provided but not defined: -disable"). The flags are now gated on
`cfg.role == "server"`, and the second guest got the same no-bootloader treatment
as the first, so its switch applies (verified: "reloading the following units …
warning: the following units failed: k3s.service").

That is where it stops:

    k3s: fatal msg="Error: --token is required"
    nebula-mesh inactive, no 100.64.x address on the guest
    sops-install-secrets inactive

So the agent has no join token (its config declares no tokenFile, and
`/var/lib/rancher/k3s/server/node-token` exists on the server) and it has no
secrets because sops is not installed there (no age key at the persisted path),
which also means no mesh certificate and therefore no route to the server.

BLOCKED on provisioning that node: age key seeded, nebula certs from
secrets/s-k3s-sigma.yaml installed, node token sealed as a secret and referenced
as tokenFile. Until then there is one node, and an edge upstream pool has nothing
to fail over to.

### Second node: secrets now land, mesh does not start

After the sops keyfile, systemd activation, the token key name and the mesh
identity declarations:

    sops-install-secrets active, k3s active, nebula-mesh: "Unit could not be found"
    /run/secrets/nebula-{ca-crt,host-crt,cobalt-lighthouse-public-ip} present

So the agent now decrypts its secrets, but no nebula service is generated in that
guest, therefore no mesh address and no route to the control plane. BLOCKED
there: the nebula profile on the second node needs the same service wiring the
first node has (its unit does not exist in the image at all).

### DNS on the Hetzner box (in progress)

`s-delta/dns.nix` existed but was never imported, and it pointed at the mail
host's secret. It is now imported and pointed at `secrets/s-delta.yaml`, which
holds one `dns_inventory` document: every zone this box serves, with its SOA and
its records. The zone files and the knot configuration are rendered at start --
the records by `render_zone.py`, the config by `s-delta-render-knot-config` -- so
the box is authoritative on :53 itself instead of forwarding into k8s or being
managed in the registrar panel. Neither the domain names nor the records live in
the repository: they are the encrypted inventory.

This replaced a per-zone `dns/zone_NNN` blob and the `dns_zones` name list. Those
blobs were generated by the web repository's mirror *from the provider's
answers*, which meant a provider change became our zone without anyone deciding
it; the inventory is now the source and the provider is compared against it
(`scripts/check-dns-inventory-drift.sh`, R5 of `docs/dns-requirements.md`). The
old hand-written `dns/knot_conf` blob is gone with them -- adding a zone is a
`sops set`, not editing YAML that only exists inside a secret.

### The inventory, and the one delta it records

`dns_inventory` is the only place a record for these zones is declared; the zone
files are projections of it (R9 of `docs/dns-requirements.md`). Zones that
deliberately differ from one another say so here rather than by omission:

- the first zone in the inventory (sorted name order) is **web only**: apex
  `SOA`/`NS`/`A`/`AAAA` and a wildcard, no `MX`, no SPF `TXT`, no `CAA`, no
  DMARC/DKIM. It does not send or receive mail.
- the other two publish `MX`, SPF, DMARC, DKIM and `CAA`, and one of them pins
  DANE under `_25._tcp.mail` rather than `_25._tcp`.

That asymmetry is the provider's data, not a bug in the renderer: it is the same
in the inventory and in what the delegated servers answer, which is exactly what
`scripts/check-dns-inventory-drift.sh` proves. Adding the missing records to the
web-only zone is a decision for the domain's owner (does it have mailboxes?), not
something a mirror should invent.

State: the module imports cleanly, the toplevel builds, and the whole start path
has been exercised off-host with the real encrypted inputs (inventory from
`secrets/s-delta.yaml`, keystore from `secrets/dns-keystore.tar.gz`, local knotd
3.6.2): every zone is rendered, loads, answers exactly one DNSKEY and is
transferable over AXFR with its signatures, with no errors. Two things that bit
the first attempt are gone: the "zone directory not picked up" start failure came
from serving the provider's pre-signed files (knot published their keys instead
of its own), and the stale-journal state now cannot survive because the journal
is under the database directory the prestart clears.
