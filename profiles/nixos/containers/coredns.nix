# CoreDNS as two replicas, one on each k3s server.
#
# k3s's built-in CoreDNS addon runs one replica and its topology spread uses
# DoNotSchedule, so losing the node that holds it took cluster DNS down for the
# full pod-eviction timeout. That broke every service lookup (Authentik could
# not resolve its PostgreSQL Service) and made the surviving node useless for
# authentication. The built-in addon is disabled and this manifest owns the
# same ServiceAccount, ConfigMap, Deployment and kube-dns Service, with two
# replicas, preferred host spread, and 30-second node-loss tolerations.
{ config, lib, profiles, ... }:
let
  cluster = profiles.nixos.containers.k3s-clusters.${config.local.k3s.etcdCluster};
  dnsPort = cluster.dnsEndpointPort;
  corefile = ''
    .:53 {
        errors
        health
        ready
        kubernetes cluster.local in-addr.arpa ip6.arpa {
          pods insecure
          fallthrough in-addr.arpa ip6.arpa
        }
        prometheus :9153
        cache 30
        loop
        reload
        loadbalance
        import /etc/coredns/custom/*.override
        forward . 1.1.1.1 9.9.9.9
    }
    import /etc/coredns/custom/*.server
  '';
  tolerations = [
    { key = "CriticalAddonsOnly"; operator = "Exists"; }
    { key = "node-role.kubernetes.io/control-plane"; operator = "Exists"; effect = "NoSchedule"; }
    {
      key = "node.kubernetes.io/not-ready";
      operator = "Exists";
      effect = "NoExecute";
      tolerationSeconds = 30;
    }
    {
      key = "node.kubernetes.io/unreachable";
      operator = "Exists";
      effect = "NoExecute";
      tolerationSeconds = 30;
    }
  ];
  docs = [
    {
      apiVersion = "v1";
      kind = "ServiceAccount";
      metadata = { name = "coredns"; namespace = "kube-system"; };
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      metadata = {
        name = "system:coredns";
        labels."kubernetes.io/bootstrapping" = "rbac-defaults";
      };
      rules = [
        {
          apiGroups = [ "" ];
          resources = [ "endpoints" "services" "pods" "namespaces" ];
          verbs = [ "list" "watch" ];
        }
        {
          apiGroups = [ "discovery.k8s.io" ];
          resources = [ "endpointslices" ];
          verbs = [ "list" "watch" ];
        }
      ];
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRoleBinding";
      metadata = {
        name = "system:coredns";
        labels."kubernetes.io/bootstrapping" = "rbac-defaults";
        annotations."rbac.authorization.kubernetes.io/autoupdate" = "true";
      };
      roleRef = { apiGroup = "rbac.authorization.k8s.io"; kind = "ClusterRole"; name = "system:coredns"; };
      subjects = [{ kind = "ServiceAccount"; name = "coredns"; namespace = "kube-system"; }];
    }
    {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = { name = "coredns"; namespace = "kube-system"; };
      data.Corefile = corefile;
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        name = "coredns";
        namespace = "kube-system";
        labels = { "k8s-app" = "kube-dns"; "kubernetes.io/name" = "CoreDNS"; };
      };
      spec = {
        replicas = 2;
        revisionHistoryLimit = 0;
        strategy = {
          type = "RollingUpdate";
          rollingUpdate = {
            maxUnavailable = 1;
            maxSurge = 0;
          };
        };
        selector.matchLabels."k8s-app" = "kube-dns";
        template = {
          metadata.labels."k8s-app" = "kube-dns";
          spec = {
            priorityClassName = "system-cluster-critical";
            serviceAccountName = "coredns";
            nodeSelector."kubernetes.io/os" = "linux";
            inherit tolerations;
            affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [
              {
                topologyKey = "kubernetes.io/hostname";
                labelSelector.matchLabels."k8s-app" = "kube-dns";
              }
            ];
            containers = [
              {
                name = "coredns";
                image = "rancher/mirrored-coredns-coredns:1.14.7";
                imagePullPolicy = "IfNotPresent";
                args = [ "-conf" "/etc/coredns/Corefile" ];
                resources = {
                  limits.memory = "170Mi";
                  requests = { cpu = "100m"; memory = "70Mi"; };
                };
                volumeMounts = [
                  { name = "config-volume"; mountPath = "/etc/coredns"; readOnly = true; }
                  { name = "custom-config-volume"; mountPath = "/etc/coredns/custom"; readOnly = true; }
                ];
                ports = [
                  { containerPort = 53; hostPort = dnsPort; name = "dns"; protocol = "UDP"; }
                  { containerPort = 53; hostPort = dnsPort; name = "dns-tcp"; protocol = "TCP"; }
                  { containerPort = 9153; name = "metrics"; protocol = "TCP"; }
                ];
                securityContext = {
                  allowPrivilegeEscalation = false;
                  capabilities = {
                    add = [ "NET_BIND_SERVICE" ];
                    drop = [ "ALL" ];
                  };
                  readOnlyRootFilesystem = true;
                };
                livenessProbe = {
                  httpGet = { path = "/health"; port = 8080; scheme = "HTTP"; };
                  initialDelaySeconds = 60;
                  periodSeconds = 10;
                  timeoutSeconds = 1;
                  successThreshold = 1;
                  failureThreshold = 3;
                };
                readinessProbe = {
                  httpGet = { path = "/ready"; port = 8181; scheme = "HTTP"; };
                  initialDelaySeconds = 0;
                  periodSeconds = 2;
                  timeoutSeconds = 1;
                  successThreshold = 1;
                  failureThreshold = 3;
                };
              }
            ];
            dnsPolicy = "Default";
            volumes = [
              {
                name = "config-volume";
                configMap = {
                  name = "coredns";
                  items = [{ key = "Corefile"; path = "Corefile"; }];
                };
              }
              {
                name = "custom-config-volume";
                configMap = { name = "coredns-custom"; optional = true; };
              }
            ];
          };
        };
      };
    }
    {
      apiVersion = "v1";
      kind = "Service";
      metadata = {
        name = "kube-dns";
        namespace = "kube-system";
        annotations = { "prometheus.io/port" = "9153"; "prometheus.io/scrape" = "true"; };
        labels = {
          "k8s-app" = "kube-dns";
          "kubernetes.io/cluster-service" = "true";
          "kubernetes.io/name" = "CoreDNS";
        };
      };
      spec = {
        selector."k8s-app" = "kube-dns";
        clusterIP = "10.43.0.10";
        clusterIPs = [ "10.43.0.10" ];
        ipFamilyPolicy = "SingleStack";
        ports = [
          { name = "dns"; port = 53; protocol = "UDP"; }
          { name = "dns-tcp"; port = 53; protocol = "TCP"; }
          { name = "metrics"; port = 9153; protocol = "TCP"; }
        ];
      };
    }
  ];
in
{
  services.k3s.manifests.coredns-ha.content = docs;

  # Overlay-facing per-cluster DNS endpoint: each cluster uses the same
  # in-cluster 10.43.0.10 ClusterIP, so the hostPort is a distinct per-cluster
  # port on each server's own overlay rather than a shared NAT/redirect. The
  # firewall opens it only on the cluster's Nebula overlay interface, never
  # globally on public/mesh/other overlay interfaces.
  networking.firewall.interfaces = lib.mkIf (config.local.k3s.role == "server") {
    ${cluster.flannelInterface} = {
      allowedTCPPorts = [ dnsPort ];
      allowedUDPPorts = [ dnsPort ];
    };
  };
}
