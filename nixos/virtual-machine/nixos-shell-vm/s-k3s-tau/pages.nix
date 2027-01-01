# The demo pages, and the ACME DNS zones, rendered from configuration.
#
# These objects used to be created with `kubectl apply` by hand, which meant a
# rebuild could not reproduce them and a second domain was a manual rollout.
# The host list comes from SOPS (`web_domains`) and the manifests are written
# into k3s's auto-deploy directory before k3s starts, so the cluster state is a
# function of the repository plus the encrypted secrets.
#
# The admin and per-client areas are *not* here: they belong to the application
# repository's runtime deployment script, which renders its own Ingress from the
# same host list. Two objects owning the same hostname is how a rollout silently
# becomes a 404.
{ config, lib, pkgs, ... }:
let
  inherit (lib) genAttrs;

  secretPath = config.sops.secrets."web_domains".path;

  # One renderer for every object that depends on the host list.
  render = pkgs.writeShellApplication {
    name = "render-cluster-pages";
    runtimeInputs = [ pkgs.coreutils pkgs.gnugrep ];
    # The heredocs are deliberately quoted: they contain YAML, not shell.
    excludeShellChecks = [ "SC2016" ];
    text = ''
            set -euo pipefail
            domains=$(tr -s ' \n' '\n' < ${lib.escapeShellArg secretPath} | grep -v '^$' || true)
            dir=/var/lib/rancher/k3s/server/manifests
            mkdir -p "$dir"
            if [ -z "$domains" ]; then
              rm -f "$dir/home-ingress.yaml" "$dir/acme-zones.yaml"
              exit 0
            fi

            # --- pages -----------------------------------------------------------
            cat > "$dir/home-pages.yaml" <<'YAML'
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

            # --- ingresses -------------------------------------------------------
            {
              echo "apiVersion: networking.k8s.io/v1"
              echo "kind: Ingress"
              echo "metadata: { name: home-page, namespace: home }"
              echo "spec:"
              echo "  ingressClassName: traefik"
              echo "  rules:"
              for d in $domains; do
                printf '    - host: %s\n' "$d"
                printf '      http: { paths: [ { path: /, pathType: Prefix, backend: { service: { name: home-page, port: { number: 80 } } } } ] }\n'
              done
            } > "$dir/home-ingress.yaml"

            # --- acme zones ------------------------------------------------------
            # One zone file per configured domain; the delegated _acme-challenge
            # subtree is served from here, so the registrar only holds the NS record.
            {
              echo "apiVersion: v1"
              echo "kind: ConfigMap"
              echo "metadata: { name: acme-dns-zone, namespace: kube-system }"
              echo "data:"
              for d in $domains; do
                printf '  "db.%s": |\n' "$d"
                printf '    $ORIGIN %s.\n' "$d"
                printf '    $TTL 60\n'
                printf '    @  IN SOA ns.%s. hostmaster.%s. (2026121101 60 60 60 60)\n' "$d" "$d"
                printf '    @  IN NS  ns.%s.\n' "$d"
                printf '    _acme-challenge IN TXT "placeholder-replaced-by-issuer"\n'
              done
              echo "---"
              echo "apiVersion: v1"
              echo "kind: ConfigMap"
              echo "metadata: { name: acme-dns-corefile, namespace: kube-system }"
              echo "data:"
              echo "  Corefile: |"
              for d in $domains; do
                printf '    %s:53 {\n      errors\n      file /zones/db.%s\n    }\n' "$d" "$d"
              done
            } > "$dir/acme-zones.yaml"
    '';
  };
in
{
  systemd.services.cluster-pages = {
    description = "Render the demo page, its ingress and the acme zones from SOPS";
    wantedBy = [ "k3s.service" ];
    before = [ "k3s.service" ];
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.ExecStart = "${render}/bin/render-cluster-pages";
  };
}
