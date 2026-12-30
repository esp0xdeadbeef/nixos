# QNAP NAS LXD compute node.
#
# Built as an ordinary NixOS LXC image from the repo; the running container
# consumes system update bundles from the mounted qnap-node share. The k3s
# agent joins the isolated testing cluster over the testing Nebula overlay.
# Every cluster credential is read from the container-scoped credential
# directory on the qnap-node share; no QNAP host credential or host mount is
# used.
{ config
, inputs
, lib
, pkgs
, relativeRepo
, profiles
, ...
}:
let
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") {
    inherit lib relativeRepo;
  };
  credentialsDir = config.local.lxdNode.credentialsDir;
  k3sReal = pkgs.k3s_1_34;
  # QTS' 5.10 kernel boots cgroup v1; the LXD instance's cgroup2 mount has no
  # controllers. The wrapper gives the k3s agent a private cgroup v1 layout in
  # its own mount namespace without disturbing systemd/QTS' cgroup layout.
  k3sPackage = pkgs.runCommand "k3s-${k3sReal.version}-qnap-cgroup-v1"
    {
      inherit (k3sReal) version;
      meta = k3sReal.meta;
    } ''
    mkdir -p $out/bin
    for f in ${k3sReal}/bin/*; do
      name=$(basename "$f")
      [ "$name" = k3s ] && continue
      ln -s "$f" "$out/bin/$name"
    done
    cat > $out/bin/k3s <<'WRAPPER'
    #!${pkgs.runtimeShell}
    set -euo pipefail
    if [ "$1" = "agent" ]; then
      if [ ! -e /dev/kmsg ]; then
        ${pkgs.coreutils}/bin/mknod /dev/kmsg c 1 11 2>/dev/null || true
        ${pkgs.coreutils}/bin/chmod 0600 /dev/kmsg 2>/dev/null || true
      fi
      # QTS' device cgroup blocks /dev/kmsg; kubelet only needs the OOM
      # watcher node to open, so give this private namespace a readable sink.
      ${pkgs.util-linux}/bin/mount --bind /dev/null /dev/kmsg
      if [ "$(${pkgs.coreutils}/bin/stat -f -c %T /sys/fs/cgroup)" = "cgroup2fs" ] && \
        ! ${pkgs.gnugrep}/bin/grep -qw cpu /sys/fs/cgroup/cgroup.controllers; then
        ${pkgs.util-linux}/bin/umount /sys/fs/cgroup
        ${pkgs.util-linux}/bin/mount -t tmpfs -o mode=0755 tmpfs /sys/fs/cgroup
        for c in cpu cpuacct cpuset memory blkio devices freezer hugetlb perf_event pids; do
          ${pkgs.coreutils}/bin/mkdir -p "/sys/fs/cgroup/$c"
          ${pkgs.util-linux}/bin/mount -t cgroup -o "$c" none "/sys/fs/cgroup/$c"
        done
        ${pkgs.coreutils}/bin/mkdir -p /sys/fs/cgroup/systemd
        ${pkgs.util-linux}/bin/mount -t cgroup -o none,name=systemd none /sys/fs/cgroup/systemd || true
      fi
      # k3s picks containerd's systemd cgroup driver when INVOCATION_ID is set;
      # the private cgroup-v1 layout is cgroupfs-managed, not container-systemd.
      unset INVOCATION_ID
    fi
    # QTS lacks nftables; kube-proxy needs the legacy iptables tables instead.
    shim=/run/qnap-k3s-bin
    ${pkgs.coreutils}/bin/mkdir -p "$shim"
    ${pkgs.coreutils}/bin/ln -sf ${pkgs.iptables}/bin/iptables-legacy "$shim/iptables"
    ${pkgs.coreutils}/bin/ln -sf ${pkgs.iptables}/bin/iptables-legacy-save "$shim/iptables-save"
    ${pkgs.coreutils}/bin/ln -sf ${pkgs.iptables}/bin/iptables-legacy-restore "$shim/iptables-restore"
    ${pkgs.coreutils}/bin/ln -sf ${pkgs.iptables}/bin/ip6tables-legacy "$shim/ip6tables"
    ${pkgs.coreutils}/bin/ln -sf ${pkgs.iptables}/bin/ip6tables-legacy-save "$shim/ip6tables-save"
    ${pkgs.coreutils}/bin/ln -sf ${pkgs.iptables}/bin/ip6tables-legacy-restore "$shim/ip6tables-restore"
    export PATH="$shim:${k3sReal}/bin:${lib.makeBinPath [ pkgs.kmod pkgs.socat pkgs.iptables pkgs.iproute2 pkgs.ipset pkgs."bridge-utils" pkgs.ethtool pkgs."util-linuxMinimal" pkgs."conntrack-tools" pkgs.runc pkgs.bashInteractive pkgs.shadow ]}:$PATH"
    exec ${k3sReal}/bin/.k3s-wrapped "$@"
    WRAPPER
    chmod +x $out/bin/k3s
  '';
in
{
  imports = [
    inputs.sops-nix.nixosModules.sops
    profiles.nixos.containers.lxd-node
    profiles.nixos.containers.k3s
    profiles.nixos.network.nebula-cluster
  ];

  networking.hostName = "s-qnap-node";
  nixpkgs.hostPlatform = "aarch64-linux";
  local.lxdNode.enable = true;

  # Testing cluster chosen for the first join: isolated trust zone with its own
  # etcd/API/overlay, verified in the testing lane before any production join.
  local.network.nebula-clusters.testing = {
    enable = true;
    listenPort = 4250;
    runtimeFiles = {
      enable = true;
      caFile = "${credentialsDir}/nebula/testing/ca.crt";
      certFile = "${credentialsDir}/nebula/testing/host.crt";
      keyFile = "${credentialsDir}/nebula/testing/host.key";
      endpointFile = "${credentialsDir}/nebula/testing/lighthouse-endpoint";
    };
  };

  local.k3s = {
    enable = true;
    role = "agent";
    serverAddr = "https://100.68.0.21:6443";
    # Nebula testing address of this node; also pins k3s nodeIP/nodeExternalIP
    # and the flannel underlay to the testing overlay.
    tlsSans = [ "100.68.0.23" ];
    etcdCluster = "testing";
    nebulaService = "nebula-testing.service";
    tokenFile = "${credentialsDir}/k3s/token";
    persistRoot = config.local.lxdNode.stateDir;
    stateRoot = config.local.lxdNode.stateDir;
    instanceIdFile = "${config.local.lxdNode.stateDir}/k3s-instance-id";
  };

  # QTS 5.10 booted its cgroup v1 hierarchies and exposes no cgroup2 CPU
  # controller; k3s 1.36 (Kubernetes 1.36) requires cgroup v2. k3s 1.34 still
  # supports the host's cgroup v1 layout and is within the kubelet skew of the
  # 1.36 testing control plane.
  services.k3s.package = k3sPackage;
  # QTS' unprivileged LXC kernel rejects overlayfs mounts; containerd's native
  # snapshotter works inside the container without host overlay privileges.
  services.k3s.extraFlags = [
    "--snapshotter=native"
    "--kubelet-arg=feature-gates=KubeletInUserNamespace=true"
  ];
  # The private cgroup-v1 layout is cgroupfs-managed; container systemd stays
  # on the host's cgroup2 namespace.
  services.k3s.extraKubeletConfig = {
    cgroupDriver = "cgroupfs";
    # QTS binds the container to a 3-CPU cpuset (0,2-3); skip the per-QoS
    # kubepods parent cgroup whose full 0-3 cpuset write is rejected there.
    cgroupsPerQOS = false;
    enforceNodeAllocatable = [ ];
  };
  nixpkgs.config.permittedInsecurePackages = [
    "k3s-1.34.13+k3s1"
    "k3s-1.34.13+k3s1-qnap-cgroup-v1"
  ];
  systemd.services.k3s.serviceConfig.PrivateMounts = true;

  networking.firewall.trustedInterfaces = [ "nebula.testing" ];

  # The runtime credentials live on the share; wait for it before the k3s
  # preflight and the Nebula config generation read them.
  systemd.services.k3s-secret-preflight.unitConfig.RequiresMountsFor = [ config.local.lxdNode.shareMount ];
  systemd.services.nebula-testing.unitConfig.RequiresMountsFor = [ config.local.lxdNode.shareMount ];

  users.users.root.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "s-agents" "l-esp" "l-portal" ];

  system.stateVersion = "26.11";
}
