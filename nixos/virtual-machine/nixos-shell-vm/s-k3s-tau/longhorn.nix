# Longhorn replicated block storage for the k3s workloads.
#
# The chart is applied once from the control-plane host's auto-deploy
# directory; the resources live in etcd for both server nodes. Two replicas
# (one per k3s VM) keep a volume available while either VM is down.
{ ... }:
{
  services.k3s.autoDeployCharts.longhorn = {
    name = "longhorn";
    repo = "https://charts.longhorn.io";
    version = "1.13.0";
    hash = "sha256-5X8BDSqLzw2luLA//s9Jxbw13cJmNYjOjyK3VnthM+0=";
    targetNamespace = "longhorn-system";
    createNamespace = true;
    values = {
      persistence = {
        defaultClass = false;
        defaultClassReplicaCount = 2;
        defaultFsType = "ext4";
        reclaimPolicy = "Retain";
        volumeBindingMode = "Immediate";
      };
      defaultSettings = {
        defaultReplicaCount = {
          v1 = 2;
          v2 = 2;
        };
        storageOverProvisioningPercentage = 100;
        storageMinimalAvailablePercentage = 5;
        nodeDownPodDeletionPolicy = "delete-both-statefulset-and-deployment-pod";
        autoDeletePodWhenVolumeDetachedUnexpectedly = true;
        replicaSoftAntiAffinity = false;
        replicaZoneSoftAntiAffinity = false;
        upgradeChecker = false;
      };
      longhornUI.replicas = 1;
    };
  };
}
