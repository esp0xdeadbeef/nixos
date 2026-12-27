# Traefik, declared here instead of taken from k3s's built-in addon.
#
# k3s re-applies its addon manifest on every start: the Helm job reinstalls the
# chart, which resets the Service (new random nodePorts) and drops any hostPort
# or hostNetwork settings. That is why the ingress kept disappearing after a
# rebuild and why the edge saw a timeout instead of a listener.
#
# With the addon disabled this DaemonSet owns 80/443 on the node directly, so the
# public edge dials the mesh address and no klipper-lb / kube-proxy hop is
# involved in the data path.
{ lib, pkgs, ... }:
let
  image = "rancher/mirrored-library-traefik:3.7.15";
  # The k3s module *renders* manifests from this value; handing it a pre-rendered
  # file produced a document whose only key was "source", so the DaemonSet never
  # existed and the edge answered 502. The objects go in as they are.
  docs = [
    {
      apiVersion = "v1";
      kind = "ServiceAccount";
      metadata = { name = "traefik"; namespace = "kube-system"; };
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      metadata.name = "traefik";
      rules = [
        { apiGroups = [ "" ]; resources = [ "services" "endpoints" "secrets" "pods" "nodes" "namespaces" ]; verbs = [ "get" "list" "watch" ]; }
        { apiGroups = [ "discovery.k8s.io" ]; resources = [ "endpointslices" ]; verbs = [ "get" "list" "watch" ]; }
        { apiGroups = [ "extensions" "networking.k8s.io" ]; resources = [ "ingresses" "ingressclasses" ]; verbs = [ "get" "list" "watch" ]; }
        { apiGroups = [ "extensions" "networking.k8s.io" ]; resources = [ "ingresses/status" ]; verbs = [ "update" ]; }
      ];
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRoleBinding";
      metadata.name = "traefik";
      roleRef = { apiGroup = "rbac.authorization.k8s.io"; kind = "ClusterRole"; name = "traefik"; };
      subjects = [{ kind = "ServiceAccount"; name = "traefik"; namespace = "kube-system"; }];
    }
    {
      # Without this object Traefik (filtered to class "traefik") has nothing to
      # match, drops every route and answers 404 for hosts that resolve fine.
      apiVersion = "networking.k8s.io/v1";
      kind = "IngressClass";
      metadata.name = "traefik";
      spec.controller = "traefik.io/ingress-controller";
    }
    {
      apiVersion = "apps/v1";
      kind = "DaemonSet";
      metadata = { name = "traefik"; namespace = "kube-system"; labels.app = "traefik"; };
      spec = {
        selector.matchLabels.app = "traefik";
        template = {
          metadata.labels.app = "traefik";
          spec = {
            serviceAccountName = "traefik";
            # Without this the projected token is missing and the ingress
            # provider refuses to start ("open .../serviceaccount/token").
            automountServiceAccountToken = true;
            hostNetwork = true;
            dnsPolicy = "ClusterFirstWithHostNet";
            containers = [
              {
                name = "traefik";
                image = image;
                args = [
                  "--entrypoints.web.address=:80"
                  "--entrypoints.websecure.address=:443"
                  # TLS terminates at the public edge and the edge forwards
                  # plain HTTP here with X-Forwarded-Proto: https. Traefik
                  # normally overwrites that header from its own connection
                  # scheme; trust the edge header so Authentik/OIDC builds
                  # https issuers and redirect URIs instead of http.
                  "--entrypoints.web.forwardedHeaders.insecure=true"
                  "--entrypoints.websecure.forwardedHeaders.insecure=true"
                  "--providers.kubernetesingress.ingressclass=traefik"
                  "--api.dashboard=false"
                  # Never hang forever on a stale pod endpoint whose node just
                  # died; fail fast so the client sees 502 while Kubernetes
                  # reschedules the endpoint.
                  "--serversTransport.forwardingTimeouts.dialTimeout=3s"
                  "--serversTransport.forwardingTimeouts.responseHeaderTimeout=10s"
                ];
                ports = [
                  { name = "web"; containerPort = 80; hostPort = 80; protocol = "TCP"; }
                  { name = "websecure"; containerPort = 443; hostPort = 443; protocol = "TCP"; }
                  { name = "traefik"; containerPort = 8080; protocol = "TCP"; }
                ];
              }
            ];
          };
        };
      };
    }
    {
      # The public edge on s-delta is itself an ingress-only k3s node (tainted
      # NoSchedule). Its local Traefik listens on 8080/8443 so the host's nginx
      # can keep owning public 80/443 and terminate TLS/ACME. This DaemonSet
      # targets only that ingress node; the `traefik` DaemonSet above remains
      # on the untainted control-plane servers.
      apiVersion = "apps/v1";
      kind = "DaemonSet";
      metadata = { name = "traefik-ingress"; namespace = "kube-system"; labels.app = "traefik-ingress"; };
      spec = {
        selector.matchLabels.app = "traefik-ingress";
        template = {
          metadata.labels.app = "traefik-ingress";
          spec = {
            serviceAccountName = "traefik";
            automountServiceAccountToken = true;
            hostNetwork = true;
            dnsPolicy = "ClusterFirstWithHostNet";
            nodeSelector = {
              ingress-node = "true";
              # Edge Traefik belongs only to the public edge node (s-delta);
              # fake-prod servers may carry the ingress label but must run the
              # regular :80/:443 Traefik DaemonSet without port conflicts.
              "kubernetes.io/hostname" = "s-delta";
            };
            tolerations = [
              { key = "ingress"; operator = "Exists"; effect = "NoSchedule"; }
            ];
            containers = [
              {
                name = "traefik";
                image = image;
                args = [
                  "--entrypoints.web.address=:8080"
                  "--entrypoints.websecure.address=:8443"
                  "--entrypoints.web.forwardedHeaders.insecure=true"
                  "--entrypoints.websecure.forwardedHeaders.insecure=true"
                  "--providers.kubernetesingress.ingressclass=traefik"
                  "--api.dashboard=false"
                  "--serversTransport.forwardingTimeouts.dialTimeout=3s"
                  "--serversTransport.forwardingTimeouts.responseHeaderTimeout=10s"
                ];
                ports = [
                  { name = "web"; containerPort = 8080; hostPort = 8080; protocol = "TCP"; }
                  { name = "websecure"; containerPort = 8443; hostPort = 8443; protocol = "TCP"; }
                ];
                resources = {
                  requests = { cpu = "50m"; memory = "64Mi"; };
                  limits = { memory = "256Mi"; };
                };
              }
            ];
          };
        };
      };
    }
  ];
in
{
  services.k3s.manifests.ingress.content = docs;
}
