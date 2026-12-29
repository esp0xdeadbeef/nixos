# Per-cluster external etcd topology.
#
# Pure data so the k3s and etcd profiles stay generic: each trust zone has its
# own member names, addresses, ports, initial-cluster token and SOPS document.
# `datastoreMember` is the always-on third member each k3s server also lists in
# its datastore client pool, so a dead peer VM cannot stall the survivor.
{
  shared = {
    name = "shared";
    initialClusterToken = "autopersist-etcd";
    sopsFile = "secrets/etcd-cluster.yaml";
    secretPrefix = "";
    nebulaService = "nebula-cluster.service";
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

  prod = {
    name = "prod";
    initialClusterToken = "autopersist-etcd-prod";
    sopsFile = "secrets/etcd-prod-cluster.yaml";
    secretPrefix = "prod_";
    nebulaService = "nebula-prod-cluster.service";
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
}
