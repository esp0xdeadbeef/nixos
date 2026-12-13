# k3s state and node join: open BLOCKED items

Two things are still not right on the cluster pair, and they are the reason the
goal loop cannot be closed as "done":

1. The traefik DaemonSet declared in
   `nixos/virtual-machine/nixos-shell-vm/s-k3s-tau/ingress.nix` is rendered into
   `/var/lib/rancher/k3s/server/manifests/ingress.yaml` as multi-document JSON,
   but only the first document (ServiceAccount) is applied by the addon
   controller and by a manual `kubectl apply`. The DaemonSet therefore never
   exists, and the edge gets 502 for every host. `--disable=traefik` is set, so
   k3s's own traefik does not fill the gap.
2. `s-k3s-sigma` does not join. Its agent validates the control plane's serving
   certificate and fails with "x509: certificate signed by unknown authority"
   even when `/run/secrets/k3s-node-token` is byte-identical to the server's
   `/var/lib/rancher/server/token` (both sha256 `c913925920e1…`).

What is verified working: authoritative DNS on the Hetzner box (dual-stack,
DNSSEC-signed), the mail round trip (IMAP login, submission, delivery) and all
three web domains returning 200 with the wildcard certificate.
