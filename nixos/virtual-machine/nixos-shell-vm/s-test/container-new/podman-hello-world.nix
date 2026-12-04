{ config, pkgs, ... }:

{
  virtualisation.podman = {
    enable = true;
    autoPrune.enable = true;
    dockerCompat = false;
    extraPackages = with pkgs; [ fuse-overlayfs ];
  };

  boot.kernelModules = [ "overlay" ];
  # `security.unprivilegedUsernsClone` was removed in nixpkgs 26.11, where it
  # became a hard assertion failure. It only ever set
  # `kernel.unprivileged_userns_clone` (see nixpkgs security/misc.nix), so set
  # that sysctl directly; this is valid on both 26.05 and 26.11.
  boot.kernel.sysctl."kernel.unprivileged_userns_clone" = true;

  boot.kernelParams = [
    "systemd.unified_cgroup_hierarchy=1"
    "cgroup_no_v1=all"
  ];

  systemd.services.podman-hello-world = {

    serviceConfig = {
      ExecStartPre = [
        "${pkgs.coreutils}/bin/sleep 5"
      ];
    };
  };
  virtualisation.oci-containers.backend = "podman";

  virtualisation.oci-containers.containers.hello-world = {
    image = "quay.io/podman/hello";
    autoStart = true;
  };

}
