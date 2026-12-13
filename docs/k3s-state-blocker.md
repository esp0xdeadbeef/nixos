# k3s: what is fixed, and the one item still BLOCKED

Fixed and verified in this run:

- **Manifest rendering.** `ingress.nix` joined JSON objects with `"---\n"`, i.e.
  the separator began on the same line as the previous object. k3s applied only
  the first document, so the traefik DaemonSet never existed and the edge
  answered 502 for every host. The separator is now `"\n---\n"` and the file ends
  with a newline; after a VM restart the DaemonSet is created by k3s itself and
  every configured host returns 200, with an unconfigured host returning 404.
- **State durability.** `/var/lib/rancher` is a bind mount onto `/persist`
  (declared with `systemd.mounts`; a `fileSystems` entry never reached the
  image's fstab). `--data-dir` was rejected as a mechanism: the NixOS module
  writes manifests to the fixed `/var/lib/rancher/k3s/server/manifests` path and
  a moved data-dir silently orphans every declared manifest. `--snapshotter=native`
  is required because `/persist` cannot host overlayfs.
- **Health probe.** A single failed unit made the VM manager declare every new
  image unhealthy and revert it, which is why earlier fixes appeared not to
  apply. `mail-shared-subscriptions` is now out of the boot transaction and
  rspamd is disabled on this host; `systemctl --failed` is empty.

Still BLOCKED:

`s-k3s-sigma` does not join the cluster. Its agent starts, logs
`Running load balancer k3s-agent-load-balancer 127.0.0.1:6444 -> []` and then
loops on

    Failed to validate connection to cluster at https://100.64.0.21:6443:
    CA cert validation failed: Get "https://127.0.0.1:6444/cacerts":
    tls: failed to verify certificate: x509: certificate signed by unknown authority

What has been ruled out, each checked directly:

- token equality: `s-k3s-sigma`'s `/run/secrets/k3s-node-token` and the control
  plane's `/var/lib/rancher/server/token` (and `node-token`) hash identically
  (`7c995809ab39d243…`);
- the token's embedded CA hash equals `sha256(server-ca.crt)` on the control
  plane (`7c995809ab39d243d6a2e4f4aae59248f61c17d7d77fed294ae91a2e7b989761`);
- transport: from the agent, `openssl s_client -connect 100.64.0.21:6443` returns
  the control plane's certificate (`O=k3s, CN=k3s`, issuer
  `k3s-server-ca@1797122133`) and `ip route get 100.64.0.21` resolves via
  `dev nebula.mesh`;
- stale state: with `/persist/var/lib/rancher/agent` wiped the failure is
  identical, so it is not cached credentials.

The remaining hypothesis is that the agent's local API proxy never receives a
usable CA because its backend list is empty at bootstrap, and it then validates
its own proxy certificate against a trust store that does not contain the
cluster CA. The next step is to stop relying on implicit CA bootstrap and give
the agent the control plane's CA explicitly (distribute `server-ca.crt` through
SOPS and add it via `security.pki.certificateFiles`), then re-run the join.

Until that is solved there is one control-plane node: stateless web tolerates a
node loss through the edge's upstream pool, but there is no second voter and no
second ingress node, so the failover requirement is not met.
