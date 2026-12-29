# Per-environment external etcd topology.
#
# Pure data so the k3s and etcd profiles stay generic: each trust zone
# (prod, preprod, testing) has its own member names, overlay addresses, ports,
# initial-cluster token, SOPS document and Nebula overlay service. The
# `datastoreMember` is the always-on third member each k3s server also lists in
# its datastore client pool, so a dead peer VM cannot stall the survivor.
{
  prod = {
    name = "prod";
    initialClusterToken = "autopersist-etcd-prod";
    sopsFile = "secrets/etcd-prod-cluster.yaml";
    secretPrefix = "prod_";
    nebulaService = "nebula-prod.service";
    flannelInterface = "nebula.prod";
    datastoreMember = "s-delta-prod";
    members = [
      {
        name = "s-delta-prod";
        ip = "100.67.0.20";
        clientPort = 12379;
        peerPort = 12380;
      }
      {
        name = "s-k3s-sigma-prod";
        ip = "100.67.0.23";
        clientPort = 2379;
        peerPort = 2380;
      }
      {
        name = "s-k3s-tau-prod";
        ip = "100.67.0.24";
        clientPort = 2379;
        peerPort = 2380;
      }
    ];
  };

  preprod = {
    name = "preprod";
    initialClusterToken = "autopersist-etcd-preprod";
    sopsFile = "secrets/etcd-preprod-cluster.yaml";
    secretPrefix = "preprod_";
    nebulaService = "nebula-preprod.service";
    flannelInterface = "nebula.preprod";
    datastoreMember = "s-delta";
    members = [
      {
        name = "s-delta";
        ip = "100.66.0.20";
        clientPort = 2379;
        peerPort = 2380;
      }
      {
        name = "s-k3s-tau";
        ip = "100.66.0.21";
        clientPort = 2379;
        peerPort = 2380;
      }
      {
        name = "s-k3s-sigma";
        ip = "100.66.0.22";
        clientPort = 2379;
        peerPort = 2380;
      }
    ];
  };

  testing = {
    name = "testing";
    initialClusterToken = "autopersist-etcd-testing";
    sopsFile = "secrets/etcd-testing-cluster.yaml";
    secretPrefix = "testing_";
    nebulaService = "nebula-testing.service";
    flannelInterface = "nebula.testing";
    datastoreMember = "s-delta-testing";
    members = [
      {
        name = "s-delta-testing";
        ip = "100.68.0.20";
        clientPort = 13379;
        peerPort = 13380;
      }
      {
        name = "s-k3s-sigma-testing";
        ip = "100.68.0.21";
        clientPort = 2379;
        peerPort = 2380;
      }
      {
        name = "s-k3s-tau-testing";
        ip = "100.68.0.22";
        clientPort = 2379;
        peerPort = 2380;
      }
    ];
  };

  # Cobalt-site dedicated isolated k3s node. Embedded datastore (no shared etcd),
  # own overlay/subnet/SOPS/domains; never shares neon etcd/API/L2.
  cobalt = {
    name = "cobalt";
    initialClusterToken = "autopersist-etcd-cobalt";
    sopsFile = "secrets/etcd-cobalt-cluster.yaml";
    secretPrefix = "cobalt_";
    nebulaService = "nebula-cobalt.service";
    flannelInterface = "nebula.cobalt";
    datastoreMember = "s-k3s-cobalt";
    members = [
      {
        name = "s-k3s-cobalt";
        ip = "100.69.0.21";
        clientPort = 2379;
        peerPort = 2380;
      }
    ];
  };
}
