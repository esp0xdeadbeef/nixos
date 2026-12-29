# Static maintenance page for the production cluster's public hosts.
#
# The shared pre-prod cluster renders the same placeholder from
# s-k3s-tau/pages.nix; the dedicated prod cluster had no public workload at all,
# so apex hosts fell through to Traefik's 404 and www hosts matched the
# admin-app wildcard (also 404). Hosts are derived from the prod domains secret
# (apex + www) and the Ingress priority beats admin-app's wildcard (10).
{ config, lib, pkgs, ... }:
let
  secretPath = config.sops.secrets.prod_domains.path;
in
{
  systemd.services.prod-home-page = {
    description = "Render the production maintenance page and its Ingress from SOPS";
    wantedBy = [ "k3s.service" ];
    before = [ "k3s.service" ];
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
    path = [ pkgs.coreutils pkgs.gnugrep ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = ''
      set -euo pipefail
      if [ ! -r ${lib.escapeShellArg secretPath} ]; then
        echo "prod domains secret not installed yet; keeping existing manifests"
        exit 0
      fi
      domains=$(tr -s ' \n,' '\n' < ${lib.escapeShellArg secretPath} | grep -v '^$' || true)
      [ -n "$domains" ] || {
        echo "prod domains secret is empty" >&2
        exit 1
      }
      dir=/var/lib/rancher/k3s/server/manifests
      mkdir -p "$dir"
      tmp="$(mktemp "$dir/.home-page.XXXXXX")"
      cat > "$tmp" <<'YAML'
      apiVersion: v1
      kind: Namespace
      metadata:
        name: home
      ---
      apiVersion: v1
      kind: ConfigMap
      metadata: { name: home-page, namespace: home }
      data:
        index.html: |
          <!doctype html><meta charset="utf-8"><title>Tijdelijk niet beschikbaar</title>
          <body style="font:20px system-ui;margin:40px">Werkzaamheden. Probeer het later opnieuw.</body>
      ---
      apiVersion: apps/v1
      kind: Deployment
      metadata: { name: home-page, namespace: home }
      spec:
        replicas: 2
        strategy: { type: Recreate }
        selector: { matchLabels: { app: home-page } }
        template:
          metadata: { labels: { app: home-page } }
          spec:
            tolerations:
              - { key: "node.kubernetes.io/not-ready", operator: Exists, effect: NoExecute, tolerationSeconds: 30 }
              - { key: "node.kubernetes.io/unreachable", operator: Exists, effect: NoExecute, tolerationSeconds: 30 }
            affinity:
              podAntiAffinity:
                requiredDuringSchedulingIgnoredDuringExecution:
                  - labelSelector: { matchLabels: { app: home-page } }
                    topologyKey: kubernetes.io/hostname
            containers:
              - name: nginx
                image: nginx:alpine
                ports: [ { containerPort: 80 } ]
                volumeMounts: [ { name: site, mountPath: /usr/share/nginx/html, readOnly: true } ]
            volumes:
              - name: site
                configMap: { name: home-page }
      ---
      apiVersion: v1
      kind: Service
      metadata: { name: home-page, namespace: home }
      spec:
        selector: { app: home-page }
        ports: [ { port: 80, targetPort: 80 } ]
      YAML
      chmod 0644 "$tmp"
      mv -f "$tmp" "$dir/home-pages.yaml"

      tmp="$(mktemp "$dir/.home-ingress.XXXXXX")"
      {
        echo "apiVersion: networking.k8s.io/v1"
        echo "kind: Ingress"
        echo "metadata:"
        echo "  name: home-page"
        echo "  namespace: home"
        echo "  annotations:"
        echo "    traefik.ingress.kubernetes.io/router.priority: \"20\""
        echo "spec:"
        echo "  ingressClassName: traefik"
        echo "  rules:"
        for d in $domains; do
          for h in "$d" "www.$d"; do
            printf '    - host: %s\n' "$h"
            printf '      http: { paths: [ { path: /, pathType: Prefix, backend: { service: { name: home-page, port: { number: 80 } } } } ] }\n'
          done
        done
      } > "$tmp"
      chmod 0644 "$tmp"
      mv -f "$tmp" "$dir/home-ingress.yaml"
    '';
  };
}
