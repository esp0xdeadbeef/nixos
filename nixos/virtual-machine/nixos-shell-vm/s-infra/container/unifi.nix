{ config, pkgs, ... }:

{
  #############################################
  # Firewall (UniFi)
  #############################################

  networking.firewall.enable = false;

  virtualisation.podman = {
    enable = true;
    autoPrune.enable = true;
    dockerCompat = false;
  };

  virtualisation.oci-containers = {
    backend = "podman";
  };

  #############################################
  # UniFi Network (legacy container - active)
  #############################################
  # Rolled back to the legacy controller: it is the one that still works with
  # the existing login and UniFi cloud/app. The newer UniFi OS Server state is
  # kept alongside under /persist/var/lib/unifi-os-server for later migration.

  virtualisation.oci-containers.containers.unifi-legacy = {
    image = "docker.io/jacobalberty/unifi:v10.0.162";
    autoStart = true;
    autoRemoveOnStop = false;

    # IMPORTANT:
    # Do NOT set SYSTEM_IP.
    # UniFi must bind to 0.0.0.0 inside the container.
    environment = {
      TZ = "Africa/Johannesburg";
    };

    ports = [
      "8080:8080"
      "8443:8443"
      "3478:3478/udp"
      "10001:10001/udp"
    ];

    volumes = [
      "/persist/var/lib/unifi:/unifi"
    ];

    extraOptions = [
      "--user=unifi"
      "--network=host"
      "--init"
    ];
  };

  #############################################
  # UniFi OS Server (supported path)
  #############################################
  # Runs the official UniFi OS Server image inside the s-infra container.
  # It embeds systemd, so it needs the container cgroup namespace, a writable
  # cgroup mount and the systemd-first process mode. State lives separately
  # from the legacy controller under /persist/var/lib/unifi-os-server.

  systemd.tmpfiles.rules = [
    "d /persist/var/lib/unifi-os-server 0755 root root -"
    "d /persist/var/lib/unifi-os-server/persistent 0755 root root -"
    "d /persist/var/lib/unifi-os-server/var-log 0755 root root -"
    "d /persist/var/lib/unifi-os-server/data 0755 root root -"
    "d /persist/var/lib/unifi-os-server/srv 0755 root root -"
    "d /persist/var/lib/unifi-os-server/var-lib-unifi 0755 root root -"
    "d /persist/var/lib/unifi-os-server/var-lib-mongodb 0755 root root -"
    "d /persist/var/lib/unifi-os-server/etc-rabbitmq-ssl 0755 root root -"
  ];

  virtualisation.oci-containers.containers.unifi-os-server = {
    image = "ghcr.io/lemker/unifi-os-server:v2.0.0";
    autoStart = false;
    hostname = "unifi-os-server";

    environment = {
      TZ = "Africa/Johannesburg";
      # Inform address the UniFi devices use to reach this server (vlan2).
      UOS_SYSTEM_IP = "192.168.1.114";
    };

    capabilities = {
      NET_ADMIN = true;
      NET_RAW = true;
    };

    ports = [
      "11443:443"
      "8080:8080"
      "8443:8443"
      "8444:8444"
      "8843:8843"
      "8880:8880"
      "8881:8881"
      "8882:8882"
      "6789:6789"
      "9543:9543"
      "5671:5671"
      "28082:28082"
      "3478:3478/udp"
      "5514:5514/udp"
      "10001:10002/udp"
    ];

    volumes = [
      "/sys/fs/cgroup:/sys/fs/cgroup:rw"
      "/persist/var/lib/unifi-os-server/persistent:/persistent"
      "/persist/var/lib/unifi-os-server/var-log:/var/log"
      "/persist/var/lib/unifi-os-server/data:/data"
      "/persist/var/lib/unifi-os-server/srv:/srv"
      "/persist/var/lib/unifi-os-server/var-lib-unifi:/var/lib/unifi"
      "/persist/var/lib/unifi-os-server/var-lib-mongodb:/var/lib/mongodb"
      "/persist/var/lib/unifi-os-server/etc-rabbitmq-ssl:/etc/rabbitmq/ssl"
    ];

    extraOptions = [
      "--systemd=always"
      "--cgroupns=host"
      "--pids-limit=65536"
      "--add-host=host.docker.internal:host-gateway"
      "--add-host=host.containers.internal:host-gateway"
      "--tmpfs=/run:exec"
      "--tmpfs=/run/lock"
      "--tmpfs=/tmp:exec"
      "--tmpfs=/var/lib/journal"
      "--tmpfs=/var/opt/unifi/tmp:size=64m"
    ];
  };
}
