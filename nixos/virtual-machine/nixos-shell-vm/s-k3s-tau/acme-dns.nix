# Authoritative DNS for DNS-01 challenges, served by the cluster.
#
# Certificate issuance used to depend on a human typing `_acme-challenge` TXT
# records into the registrar's panel, because the registrar offers no API. That
# makes renewal manual and makes every hostname move a chance to type the wrong
# value. Here the zone lives in the cluster instead: the edge forwards public
# :53 into this node (see s-delta/network.nix) and the zone data is whatever the
# issuer writes.
#
# Port 5353 on the node, not 53: k3s already binds 53 for cluster DNS.
{ lib, ... }:
{
  services.k3s.manifests.acme-dns.content = [
    {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = { name = "acme-dns-corefile"; namespace = "kube-system"; };
      data.Corefile = ''
        acme.test:53 {
          errors
          file /zones/db.acme.test
        }
      '';
    }
    {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = { name = "acme-dns-zone"; namespace = "kube-system"; };
      data."db.acme.test" = ''
        $ORIGIN acme.test.
        $TTL 60
        @  IN SOA ns.acme.test. hostmaster.acme.test. (2026121101 60 60 60 60)
        @  IN NS  ns.acme.test.
        ns IN A   100.64.0.21
        _acme-challenge.demo IN TXT "cluster-served-token"
      '';
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = { name = "acme-dns"; namespace = "kube-system"; };
      spec = {
        replicas = 2;
        selector.matchLabels.app = "acme-dns";
        template = {
          metadata.labels.app = "acme-dns";
          spec = {
            tolerations = [
              { key = "node.kubernetes.io/not-ready"; operator = "Exists"; effect = "NoExecute"; tolerationSeconds = 30; }
              { key = "node.kubernetes.io/unreachable"; operator = "Exists"; effect = "NoExecute"; tolerationSeconds = 30; }
            ];
            affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
              {
                weight = 100;
                podAffinityTerm = {
                  topologyKey = "kubernetes.io/hostname";
                  labelSelector.matchLabels.app = "acme-dns";
                };
              }
            ];
            containers = [{
              name = "coredns";
              image = "rancher/mirrored-coredns-coredns:1.14.7";
              args = [ "-conf" "/etc/coredns/Corefile" ];
              ports = [
                { containerPort = 53; protocol = "UDP"; hostPort = 5353; }
                { containerPort = 53; protocol = "TCP"; hostPort = 5353; }
              ];
              volumeMounts = [
                { name = "corefile"; mountPath = "/etc/coredns"; }
                { name = "zones"; mountPath = "/zones"; }
              ];
            }];
            volumes = [
              { name = "corefile"; configMap.name = "acme-dns-corefile"; }
              { name = "zones"; configMap.name = "acme-dns-zone"; }
            ];
          };
        };
      };
    }
  ];
}
