# s-delta: the public ingress host

A copy of `s-gamma`'s configuration, repurposed as an ingress-only VPS: it owns
the public address and terminates TLS, then proxies to services that live on
owned hardware over `nebula.mesh`. It is also a tainted, ingress-only k3s
agent (`ingress-node=true`, taint `ingress=true:NoSchedule`) that runs the
public-edge `traefik-ingress` DaemonSet on 8080/8443; nginx owns public 80/443
and proxies HTTP only to that local ingress at `127.0.0.1:8080`, while the
existing third etcd member continues to run on the host. The host also carries
the production cluster's third etcd member (`etcd-prod.service`, `100.67.0.20`
ports `12379/12380`, data `/persist/var/lib/etcd-prod`) and the testing
cluster's third member (`etcd-testing.service`, `100.68.0.20` ports `13379/13380`,
data `/persist/var/lib/etcd-testing`), each with its own SOPS credentials and
token, separate from the preprod member (`etcd.service`, `100.66.0.20` ports
`2379/2380`, `/var/lib/etcd`). The host is a member/lighthouse of all three
trust-zone Nebula overlays; `s-gamma` carries the same portable edge role and
overlay memberships for active-passive switching. The public nginx edge role is
the portable `profiles/nixos/network/edge-ingress.nix` profile, which `s-gamma`
also imports.

## What is imported, and what is copied but not

The directory is a full copy of `nixos/server/s-gamma/`, so the config stays
*compatible* with it and a module can be switched on by adding one import line.
Not everything should run twice, though, and the reasons are not stylistic:

| file | imported | why |
|---|---|---|
| `base.nix`, `boot.nix`, `disko.nix`, `hardware.nix`, `packages.nix`, `ssh.nix`, `upgrade.nix` | yes | host boilerplate, no state |
| `impermanence.nix` | yes | trimmed: `/persist` holds no mail/DNS/vmail |
| `network.nix` | yes | rewritten for a Hetzner cloud NIC (no sops address env) |
| `ingress.nix` | yes | the actual job: nginx TLS/ACME edge -> local k3s ingress |
| `mail.nix`, `dns.nix`, `cert.nix`, `health.nix`, `github-token.nix`, `web.nix` | no | they are s-gamma's *services*, not its ingress. Two MX, two authoritative DNS servers and two copies of `/var/vmail` are how you corrupt mail; the ingress host must hold no durable data at all |

Their presence is deliberate: turning one on later is an import line, not a
rewrite. Their sops references still point at `secrets/s-gamma*.yaml`, so they
must be re-pointed before being imported here.

## Not copied on purpose

The live data on `s-gamma` (`/persist`: `/var/vmail`, DKIM keys, knot zones,
dovecot/postfix state, journals) is **not** migrated. This host starts with an
empty `/persist`; its persistent state is `/var/lib/acme`, the knot and etcd
state, and the k3s agent state under `/persist/var/lib/rancher` and
`/persist/k3s`.

## Mesh identity: issuing and copying the keys

The fleet CA is **not** in this repo -- only `nebula-ca-crt`. The CA key lives
next to the lighthouse, on `s-nebula` in `/persist/etc/nebula/`, and that path is
a virtiofs share of the VM on its host, so it can be used without attaching to
the guest's console:

```
100.64.0.16:/persist/vm-persists/s-nebula/etc/nebula/   # == guest /persist/etc/nebula
```

### 1. Sign the host certificate

`100.66.0.20` is the next free address (`.10`-`.19` and `.30`-`.35` are taken;
the guest's `ALLOCATIONS.md` is the register, and it is stale -- `.15`-`.18` are
in use but unlisted, so verify before picking a new one).

```bash
ssh 100.64.0.16 'cd /persist/vm-persists/s-nebula/etc/nebula && \
  sudo nebula-cert sign -ca-crt ca.crt -ca-key ca.key \
    -name s-delta -ip 100.66.0.20/24 \
    -out-crt s-delta.crt -out-key s-delta.key && \
  sudo chmod 600 s-delta.key && \
  sudo nebula-cert print -path s-delta.crt -json'
```

The `print -json` output is public certificate metadata: name, networks,
expiry. Paste-check it before trusting the cert.

### 2. Copy the key without printing it

The private key must never reach a terminal, a shell history or a chat log.
Redirect the remote `cat` straight into a file, then only ever verify sizes:

```bash
D=~/.config/s-delta; S=/persist/vm-persists/s-nebula/etc/nebula
for f in s-delta.key s-delta.crt ca.crt; do
  ssh 100.64.0.16 "sudo cat $S/$f" > "$D/$f"
done
chmod 600 "$D/s-delta.key"; wc -c "$D"/*.crt "$D"/*.key
```

### 3. Seal them into this host's SOPS document

The three PEMs are multi-line, so they go in as block scalars; the lighthouse
addresses are single-line values copied from `secrets/s-gamma.yaml` (they are
shared infrastructure, not this host's identity):

```yaml
nebula-ca-crt: |
  -----BEGIN NEBULA CERTIFICATE-----
  ...
nebula-host-crt: |
  ...
nebula-host-key: |
  ...
nebula-lighthouse-public-ip: "..."
nebula-cobalt-lighthouse-public-ip: "..."
```

Write that file as `secrets/s-delta.yaml`, then encrypt **in place** so the rule
in `.sops.yaml` (recipients: `l-esp-root`, `l-esp-deadbeef`, `s-delta`) applies:

```bash
sops -e -i secrets/s-delta.yaml
sops filestatus secrets/s-delta.yaml          # {"encrypted":true}
sops -d secrets/s-delta.yaml | grep -oE '^[a-z-]+:'   # key names only
```

Extract a single value with `sops -d --extract '["<key>"]' file > /tmp/...`
(0600, shredded afterwards) rather than letting it print.

### Working inside the guest instead (dashboard)

If the share is not available, the guest console is a tmux session on its host
and the dashboard can drive it:

```bash
nix run github:esp0xdeadbeef/dashboard -- \
  --target '100.64.0.16:sudo,sock=/run/nixos-shell/s-nebula.tmux' \
  scripts --session-file ./path/to/session.py
```

**Do not send keys into a session someone is attached to.** That console is an
interactive login; typing into it from a script lands in the middle of whatever
the human there is doing. The share path above exists precisely so the signing
step needs no console at all.

## Still to do

1. Seed the host key so `sops` can decrypt on first boot: the deploy needs
   `~/.config/s-delta/ssh_host_ed25519_key` copied to
   `/persist/etc/ssh/ssh_host_ed25519_key` (via `nixos-anywhere --extra-files`).
   Without it the host boots and cannot read its own secrets.
2. `secrets/s-delta-runtime.yaml` once the ingress terminates TLS: the domain
   list is a SOPS value (`domain-onboarding.md`), never a `.nix` literal -- and
   the pre-push privacy scan enforces that.

## Mail: public mail edge for the k3s workload

This host still runs no MTA itself, but it is the public edge for mail that
runs as a k3s Deployment on the control-plane VMs. The node carries
`svccontroller.k3s.cattle.io/enablelb=true`, so the k3s ServiceLB allow-list
puts the `svclb-mail-*` pod only on this node. Its host ports own raw IPv4
:25, :587 and :143 and forward through the `mail/mail` LoadBalancer Service to
whichever control-plane node currently hosts the mail pod.

nginx is no longer the mail upstream list. It only terminates public TLS for
:465/:993 with the ACME certificate and owns the IPv6 listeners for
:25/:587/:143; both forward to the local ServiceLB host ports on `127.0.0.1`,
so failover is Kubernetes endpoint movement rather than a hardcoded backend
node. The mail state lives on the `mail-data` Longhorn PVC and is rescheduled
with the pod; this VPS holds no mail data.

## Wildcard subdomains

`*` is a **CNAME** to the apex, so the public address is written down exactly
once (the apex `A`/`AAAA`); every other name -- wildcard, `www`, `imap` -- is a
pointer. Any subdomain therefore reaches the catch-all vhost and is proxied to
the cluster ingress:

```
dig +short probe-uuid-2.<domain> @1.1.1.1   -> CNAME to the apex -> this host's address
curl -H 'Host: probe-uuid-1.<domain>' http://<host>/  -> 404 (Traefik: reached, no route)
curl https://<domain>/                      -> 200 (the apex workload)
```

HTTPS for arbitrary subdomains needs a **wildcard certificate**, which is
DNS-01 only — and the apex is served by the registrar's nameservers, so there is
no API to write `_acme-challenge` through. Two ways out, both deliberate:

1. delegate a subdomain (`NS k3s.<domain>` -> own knot) and have cert-manager
   solve DNS-01 over RFC2136, or
2. use a registrar API token.

Until one exists, an unknown subdomain answers on HTTP and gets the default
certificate on HTTPS.
