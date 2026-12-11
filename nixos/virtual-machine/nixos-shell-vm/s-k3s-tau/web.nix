# The public site, declared -- never `kubectl apply`'d.
#
# The workload (Namespace + Deployment + Service) is static and lives here, so a
# reboot or a rebuild re-creates it. The *hostnames* are data, not code: they
# come from SOPS (`domain-onboarding.md`), so this file contains no domain
# literal and the Ingress is rendered at activation into k3s's auto-deploy
# directory, which k3s applies on its own.
#
# The image is what carries the content; until `~/github/www` builds one, the
# stock nginx page is served, which is enough to prove the path end to end.
{ config
, lib
, pkgs
, ...
}:
let
  workload = (pkgs.formats.yaml { }).generate "csot-web.yaml" {
    apiVersion = "v1";
    kind = "List";
    items = [
      {
        apiVersion = "v1";
        kind = "Namespace";
        metadata.name = "web";
      }
      {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata = {
          name = "csot-web";
          namespace = "web";
        };
        spec = {
          replicas = 1;
          selector.matchLabels.app = "csot-web";
          template = {
            metadata.labels.app = "csot-web";
            spec.containers = [
              {
                name = "nginx";
                image = "nginx:alpine";
                ports = [{ containerPort = 80; }];
                readinessProbe = {
                  httpGet = {
                    path = "/";
                    port = 80;
                  };
                };
              }
            ];
          };
        };
      }
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "csot-web";
          namespace = "web";
        };
        spec = {
          selector.app = "csot-web";
          ports = [
            {
              port = 80;
              targetPort = 80;
            }
          ];
        };
      }
    ];
  };
in
{
  services.k3s.manifests.csot-web.source = workload;

  sops.secrets."web_domains" = {
    sopsFile = ../../../../secrets/s-k3s-tau.yaml;
    restartUnits = [ "csot-web-ingress.service" ];
  };

  # One Ingress per host from the SOPS list. Written before k3s starts so the
  # auto-deploy path picks it up, and re-rendered whenever the secret changes.
  systemd.services.csot-web-ingress = {
    description = "Render the public Ingress from the SOPS host list";
    wantedBy = [ "k3s.service" ];
    before = [ "k3s.service" ];
    path = [ pkgs.coreutils ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      mkdir -p /var/lib/rancher/k3s/server/manifests
      out=/var/lib/rancher/k3s/server/manifests/csot-web-ingress.yaml
      {
        echo "apiVersion: networking.k8s.io/v1"
        echo "kind: Ingress"
        echo "metadata:"
        echo "  name: csot-web"
        echo "  namespace: web"
        echo "spec:"
        echo "  ingressClassName: traefik"
        echo "  rules:"
        tr -s ' \n' '\n' < ${config.sops.secrets."web_domains".path} | grep -v '^$' | while read -r d; do
          printf '    - host: %s\n' "$d"
          printf '      http:\n        paths:\n          - path: /\n            pathType: Prefix\n'
          printf '            backend:\n              service:\n                name: csot-web\n'
          printf '                port:\n                  number: 80\n'
        done
      } > "$out"
      cat "$out"
    '';
  };
}
