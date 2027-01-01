{ startOnBootInstances ? [ ]
, excludeInstances ? [ ]
, autoRolloutInstances ? [ ]
, autoRolloutSchedule ? "*-*-* 00,04,08,12,16,20:00:00"
}:
{ config
, inputs
, lib
, pkgs
, relativeRepo
, self
, ...
}:
let
  prodInventory = import (relativeRepo.module "prod-network/current/inventory-neon.nix") {
    hostName = "s-router-prod";
  };
  prodVlan3DnsRecords =
    prodInventory.realization.nodes."esp0xdeadbeef-neon-access-vlan3".services.dns.localRecords;
  prodVlan3DnsRecord = builtins.head prodVlan3DnsRecords;
  prodVlan3DnsName = lib.removeSuffix "." prodVlan3DnsRecord.name;
  prodVlan3DnsIpv4 = builtins.head prodVlan3DnsRecord.a;

  guestAgentHealth =
    inputs.nixos-shell-vm-manager.packages.${pkgs.stdenv.hostPlatform.system}."qga-systemd-health";

  vmFleetCheck = pkgs.writeShellApplication {
    name = "nixos-shell-vm-fleet-check";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      exec python3 ${./vm-fleet-check.py} "$@"
    '';
  };

  qgaSocketFor = vmName: "/run/nixos-shell-vm-manager/${vmName}/qga.sock";

  qgaHealthCommandFor =
    vmName:
    lib.escapeShellArgs [
      (lib.getExe guestAgentHealth)
      (qgaSocketFor vmName)
    ];


  # vhost tap attachment data (host side). A vhost NIC renders as
  # `-netdev tap,ifname=tap-<nicId>,vhost=on,queues=N`, which qemu does NOT
  # bridge, so the host must enslave it. Inert while a VM uses `-nic bridge`.
  vhostBridge = "vmbr4";
  vhostNics = {
    s-router-nixos = [
      "nic0"
      "nic1"
      "nic2"
      "nic3"
      "nic4"
      "nic5"
    ];
  };
  attachLine = nic: "attach tap-" + nic + " " + vhostBridge;

  qgaArgumentsFor = vmName: [
    "-chardev"
    "socket,id=qga0,path=${qgaSocketFor vmName},server=on,wait=off"
    "-device"
    "virtserialport,chardev=qga0,name=org.qemu.guest_agent.0"
  ];

  inferenceHealthCommand = ''
    set -euo pipefail
    /run/current-system/sw/bin/nvidia-smi \
      --query-gpu=name,memory.total,driver_version \
      --format=csv,noheader >/dev/null
    /run/current-system/sw/bin/systemctl is-active \
      container@s-llm-inference-container.service \
      ollama.service >/dev/null
    /run/current-system/sw/bin/curl --fail --silent --show-error \
      http://127.0.0.1:11434/api/version >/dev/null
    /run/current-system/sw/bin/nixos-container run s-llm-inference-container -- \
      /run/current-system/sw/bin/systemctl is-active ollama.service >/dev/null
    /run/current-system/sw/bin/nixos-container run s-llm-inference-container -- \
      /run/current-system/sw/bin/curl --fail --silent --show-error \
      http://127.0.0.1:11434/api/version >/dev/null
  '';

  pinRefreshFlakeRef = "path:${inputs.pin-refresh-source}";

  routerCriticalUnits = [
    "systemd-networkd.service"
    "container@access-vlan2.service"
    "container@access-vlan3.service"
    "container@access-vlan7.service"
    "container@core.service"
    "container@downstream-selector.service"
    "container@policy.service"
    "container@upstream-selector.service"
  ];

  routerHealthCommand = ''
    status=0
    for unit in "$@"; do
      if state=$(/run/current-system/sw/bin/systemctl is-active "$unit" 2>&1); then
        :
      else
        status=1
      fi
      printf '%s=%s\n' "$unit" "$state"
    done

    if [[ "$status" -ne 0 ]]; then
      exit "$status"
    fi

    # Prod guard: a router whose rendered firewall lost its public-ingress
    # DNAT/SNAT/exact-forward rules must fail health and roll back instead of
    # being promoted (the 2027-01-01 neon production ingress outage).
    nft=/run/current-system/sw/bin/nft
    systemd_run=/run/current-system/sw/bin/systemd-run
    if ! core_rules=$("$systemd_run" --machine=core --pipe --wait --collect "$nft" list ruleset 2>/dev/null); then
      printf 'core-public-ingress=unreadable\n'
      exit 1
    fi
    for needle in 'dnat to' 'snat to' 'ct status dnat'; do
      if [[ "$core_rules" != *"$needle"* ]]; then
        printf 'core-public-ingress-rule=%s=missing\n' "$needle"
        status=1
      fi
    done
    if [[ "$status" -ne 0 ]]; then
      exit "$status"
    fi

    ip=/run/current-system/sw/bin/ip
    bash=/run/current-system/sw/bin/bash
    ping=/run/current-system/sw/bin/ping
    sleep=/run/current-system/sw/bin/sleep
    sysctl=/run/current-system/sw/bin/sysctl
    namespace=gamp-vlan2-health
    host_interface=gamp-v2-host
    client_interface=gamp-v2-client

    # Resolve coreutils at eval time. This block used to glob
    # /nix/store/*-coreutils-*/bin/{mkdir,rm} and take [0], which picks an
    # arbitrary coreutils from any generation in the store. The router guest
    # has coreutils commented out of its systemPackages, so the tools are not
    # at /run/current-system/sw/bin and a plain path cannot be used either.
    mkdir_bin=${lib.getExe' pkgs.coreutils "mkdir"}
    rm_bin=${lib.getExe' pkgs.coreutils "rm"}

    [[ -x "$mkdir_bin" && -x "$rm_bin" ]]

    cleanup_vlan2_health() (
      set +e
      "$ip" netns del "$namespace" >/dev/null 2>&1
      "$ip" link del "$host_interface" >/dev/null 2>&1
      "$rm_bin" -rf -- "/etc/netns/$namespace"
    )

    trap cleanup_vlan2_health EXIT
    trap 'exit 1' HUP INT TERM
    cleanup_vlan2_health

    "$ip" netns add "$namespace"
    "$ip" netns exec "$namespace" "$sysctl" -q -w \
      net.ipv6.conf.all.disable_ipv6=0 \
      net.ipv6.conf.default.disable_ipv6=0 \
      net.ipv6.conf.all.forwarding=0 \
      net.ipv6.conf.default.accept_ra=2 \
      net.ipv6.conf.default.accept_ra_mtu=1
    "$ip" link add "$host_interface" type veth peer name "$client_interface"
    "$ip" link set "$host_interface" master lan2
    "$ip" link set "$host_interface" up
    "$ip" link set "$client_interface" netns "$namespace"
    "$ip" -n "$namespace" link set lo up
    "$ip" netns exec "$namespace" "$sysctl" -q -w \
      "net.ipv6.conf.$client_interface.disable_ipv6=0" \
      "net.ipv6.conf.$client_interface.accept_ra=2" \
      "net.ipv6.conf.$client_interface.accept_ra_mtu=1" \
      "net.ipv6.conf.$client_interface.autoconf=1"
    "$ip" -n "$namespace" link set "$client_interface" address 02:00:00:02:fe:01
    "$ip" -n "$namespace" link set "$client_interface" up
    "$ip" -n "$namespace" address add 192.168.1.254/24 dev "$client_interface"
    "$ip" -n "$namespace" route add default via 192.168.1.1

    vlan2_ipv6_ready=false
    for _ in {1..30}; do
      ipv6_mtu=$(
        "$ip" netns exec "$namespace" "$sysctl" -n \
          "net.ipv6.conf.$client_interface.mtu"
      )
      if [[ "$ipv6_mtu" == 1492 ]] \
        && "$ip" -n "$namespace" -6 route show default proto ra \
          | /run/current-system/sw/bin/grep -q '^default' \
        && "$ip" -n "$namespace" -6 address show \
          dev "$client_interface" scope global -tentative \
          | /run/current-system/sw/bin/grep -q 'inet6 '; then
        vlan2_ipv6_ready=true
        break
      fi
      "$sleep" 0.5
    done

    [[ "$vlan2_ipv6_ready" == true ]]

    "$mkdir_bin" -p "/etc/netns/$namespace"
    printf 'nameserver 192.168.1.1\noptions timeout:2 attempts:2\n' \
      >"/etc/netns/$namespace/resolv.conf"

    "$ip" netns exec "$namespace" "$bash" -c '
      vlan3_dns_seen=false
      while read -r address _; do
        [[ "$address" == ${prodVlan3DnsIpv4} ]] || exit 1
        vlan3_dns_seen=true
      done < <(
        /run/current-system/sw/bin/getent ahostsv4 ${prodVlan3DnsName}
      )
      [[ "$vlan3_dns_seen" == true ]]
      exec 3<>/dev/tcp/example.com/80 2>/dev/null || exit 1
      printf "HEAD / HTTP/1.0\r\nHost: example.com\r\nConnection: close\r\n\r\n" >&3
      IFS= read -r -t 10 status <&3 || exit 1
      [[ "$status" == HTTP/* ]]
    ' >/dev/null 2>&1

    "$ip" netns exec "$namespace" "$ping" -6 -n -q \
      -c 3 -W 2 -M do -s 1444 2606:4700:4700::1111 \
      >/dev/null 2>&1

    cleanup_vlan2_health
    trap - EXIT HUP INT TERM

    if "$ip" link show "$host_interface" >/dev/null 2>&1 \
      || "$ip" netns exec "$namespace" "$bash" -c : >/dev/null 2>&1 \
      || [[ -e "/etc/netns/$namespace" ]]; then
      exit 1
    fi

    printf 'vlan2-client=healthy\n'
  '';

  vms = [
    {
      name = "s-infra";
      description = "Infra VM (nixos-shell)";
    }
    {
      name = "s-k3s-sigma";
      description = "k3s agent VM (nixos-shell)";
      storageSize = "20G";
      stopGraceSeconds = 30;
    }
    {
      name = "s-k3s-tau";
      description = "k3s control plane VM (nixos-shell)";
      storageSize = "20G";
      stopGraceSeconds = 30;
    }
    {
      name = "s-k3s-sigma-prod";
      description = "Dedicated production k3s server VM (nixos-shell)";
      storageSize = "40G";
      stopGraceSeconds = 30;
    }
    {
      name = "s-k3s-tau-prod";
      description = "Dedicated production k3s control-plane server VM (nixos-shell)";
      storageSize = "40G";
      stopGraceSeconds = 30;
    }
    {
      name = "s-k3s-sigma-testing";
      description = "Dedicated testing k3s server VM (nixos-shell)";
      storageSize = "40G";
      stopGraceSeconds = 30;
    }
    {
      name = "s-k3s-tau-testing";
      description = "Dedicated testing k3s control-plane server VM (nixos-shell)";
      storageSize = "40G";
      stopGraceSeconds = 30;
    }
    {
      name = "s-nebula";
      description = "Nebula VM (nixos-shell)";
    }
    {
      name = "s-nebula-garnet";
      description = "garnet overlay Nebula lighthouse (nixos-shell)";
      storageSize = "4G";
      stopGraceSeconds = 30;
    }
    {
      name = "s-agents";
      description = "P0 autonomous worker and break-glass box (nixos-shell)";
    }
    {
      name = config.local.testingLane.lowPriorityVmName;
      description = "Dedicated low-priority non-P0/P1 testing VM (on-demand, never auto-starts)";
      storageSize = "20G";
      stopGraceSeconds = 30;
      testingLane = true;
      activation = {
        startOnBoot = false;
        restartOnGuestShutdown = false;
        rolloutCandidateOnGuestShutdown = false;
        useCandidateOnExplicitStart = false;
      };
      runnerServiceConfig = {
        Nice = 19;
        CPUWeight = 10;
        IOWeight = 10;
        MemoryHigh = "4G";
        OOMScoreAdjust = 1000;
      };
    }
    {
      name = "s-mail-classifier";
      description = "Move-only hosted mailbox classifier VM (nixos-shell)";
      storageSize = "8G";
    }
    {
      name = "s-llm-inference";
      description = "GPU-backed Ollama inference VM (nixos-shell)";
      persistentDisk = false;
      healthCheck = {
        command = lib.escapeShellArgs [
          (lib.getExe guestAgentHealth)
          (qgaSocketFor "s-llm-inference")
          "/run/current-system/sw/bin/bash"
          "-c"
          inferenceHealthCommand
        ];
        timeoutSeconds = 20;
        retries = 360;
        intervalSeconds = 5;
      };
    }
    {
      name = "s-router-clab";
      description = "s-router-clab VM (nixos-shell)";
      activation.refreshPins = true;
    }
    {
      name = "s-router-nixos";
      description = "s-router-nixos VM (nixos-shell)";
      activation.refreshPins = true;
    }
    {
      name = "s-router-neon-new";
      description = "Production router testing VM (nixos-shell) — never auto-starts";
    }
    {
      name = "s-router-neon-prod";
      description = "Production router canary VM (nixos-shell)";
      activation.rolloutCandidateOnGuestShutdown = true;
      healthCheck = {
        command = lib.escapeShellArgs (
          [
            (lib.getExe guestAgentHealth)
            (qgaSocketFor "s-router-neon-prod")
            "/run/current-system/sw/bin/bash"
            "-c"
            routerHealthCommand
            "qga-systemd-health"
          ]
          ++ routerCriticalUnits
        );
        timeoutSeconds = 120;
        retries = 60;
        intervalSeconds = 3;
      };
    }
    {
      name = "s-router-legacy-prod";
      description = "Legacy production router fallback VM (nixos-shell)";
      activation.rolloutCandidateOnGuestShutdown = true;
      healthCheck = {
        command = lib.escapeShellArgs (
          [
            (lib.getExe guestAgentHealth)
            (qgaSocketFor "s-router-legacy-prod")
            "/run/current-system/sw/bin/bash"
            "-c"
            routerHealthCommand
            "qga-systemd-health"
          ]
          ++ routerCriticalUnits
        );
        timeoutSeconds = 120;
        retries = 60;
        intervalSeconds = 3;
      };
    }
    {
      name = "s-router-test-clients";
      description = "s-router-test-clients VM (nixos-shell)";
      activation.refreshPins = true;
    }
    {
      name = "s-router-vpn-egress";
      description = "VPN-egress VM (nixos-shell)";
    }
    {
      name = "s-gameserver";
      description = "Gameserver VM (nixos-shell)";
    }
    {
      name = "s-test";
      description = "s-test (nixos-shell)";
    }
    {
      name = "s-nebula-cobalt";
      description = "cobalt nebula lighthouse (nixos-shell)";
      storageSize = "4G";
      stopGraceSeconds = 30;
    }
    # NOTE: there is no `s-tang` instance.  Tang (NBDE) runs as a host
    # container on s-nodus (nixos/server/s-nodus/tang.nix), not a nixos-shell
    # VM, so it has no `nixosConfigurations.s-tang` image for this inventory to
    # reference.
    {
      name = "s-ap-nighthawk";
      description = "cobalt Nighthawk AP (mt7925u) on the cobalt trunk";
      persistentDisk = false;
      stopGraceSeconds = 30;
      qemuArguments = [
        "-usb"
        "-device"
        "qemu-xhci,id=xhci"
        "-device"
        "usb-host,vendorid=0x0846,productid=0x9072,bus=xhci.0"
      ];
    }
  ];

  configuredVms = builtins.filter
    (vm: !(vm.testingLane or false) || config.local.testingLane.enable)
    vms;
  allVmNames = map (vm: vm.name) configuredVms;
  keptVms = builtins.filter (vm: !(builtins.elem vm.name excludeInstances)) configuredVms;
  unknownStartOnBootInstances = lib.subtractLists allVmNames startOnBootInstances;
  unknownExcludeInstances = lib.subtractLists allVmNames excludeInstances;
  nonProdInstanceNames = lib.unique (
    config.local.testingLane.nonProdInstances
    ++ [ config.local.testingLane.lowPriorityVmName ]
  );
  startOnBootAllowed = name:
    builtins.elem name startOnBootInstances
    && (
      !(builtins.elem name nonProdInstanceNames)
      || builtins.elem name config.local.testingLane.alwaysOnTestExemptInstances
    );

  mkInstance = vm: {
    inherit (vm) name;
    value = {
      inherit (vm) description;
      image = self.nixosConfigurations.${vm.name}.config.system.build.nixos-shell;
      activation = {
        startOnBoot = startOnBootAllowed vm.name;
      }
      // (vm.activation or { });
      healthCheck = vm.healthCheck or {
        command = qgaHealthCommandFor vm.name;
        timeoutSeconds = 10;
        retries = 60;
        intervalSeconds = 2;
      };
      storage.persistentDisk = {
        enable = vm.persistentDisk or true;
        fileName = "state.qcow2";
        size = vm.storageSize or "100G";
      };
      runner = {
        stopGraceSeconds = vm.stopGraceSeconds or 60;
        qemuArguments = qgaArgumentsFor vm.name ++ (vm.qemuArguments or [ ]);
        serviceConfig = vm.runnerServiceConfig or { };
      }
      // lib.optionalAttrs (vm ? runnerRelativePath)
        {
          relativePath = vm.runnerRelativePath;
        };
    }
    // lib.optionalAttrs (vm.activation.refreshPins or false) {
      pinRefresh = {
        flakeRef = pinRefreshFlakeRef;
        flakeAttribute = "nixosConfigurations.${vm.name}.config.system.build.nixos-shell";
      };
    };
  };
in
{
  imports = [
    (relativeRepo.module "profiles/nixos/testing-lane.nix")
  ];

  assertions = [
    {
      assertion = unknownStartOnBootInstances == [ ];
      message = "Unknown nixos-shell start-on-boot instances: ${lib.concatStringsSep ", " unknownStartOnBootInstances}";
    }
    {
      assertion = unknownExcludeInstances == [ ];
      message = "Unknown nixos-shell excluded instances: ${lib.concatStringsSep ", " unknownExcludeInstances}";
    }
    {
      assertion = lib.all
        (name:
          !(builtins.elem name startOnBootInstances)
          || !(builtins.elem name nonProdInstanceNames)
          || builtins.elem name config.local.testingLane.alwaysOnTestExemptInstances)
        startOnBootInstances;
      message = "Non-prod/test VM instances must not be in startOnBootInstances (start them on demand with testing-lane): ${lib.concatStringsSep ", " startOnBootInstances}";
    }
  ];

  environment.systemPackages = [ vmFleetCheck ];

  # Expected image per managed VM from this host generation, so the fleet check
  # can detect a running guest that was left on an older image.
  environment.etc."nixos-shell-vm-manager/expected-images.json".text =
    builtins.toJSON (
      lib.mapAttrs
        (_: instance: toString instance.image)
        (lib.filterAttrs (_: instance: instance.enable) config.services.nixosShellVmManager.instances)
    );

  systemd.services.vhost-tap-attach = {
    description = "Enslave vhost-net tap devices of router VMs to their bridges";
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.iproute2
      pkgs.coreutils
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -u

      attach() {
        tap="$1"
        bridge="$2"
        i=0
        while [ "$i" -lt 120 ]; do
          if ip link show dev "$tap" >/dev/null 2>&1; then
            ip link set dev "$tap" master "$bridge"
            ip link set dev "$tap" up
            echo "attached $tap -> $bridge"
            return 0
          fi
          i=$((i + 1))
          sleep 1
        done
        echo "NOTE: $tap did not appear (VM not using vhost, or not running)"
        return 0
      }
    ''
    + lib.concatMapStringsSep "\n" attachLine (lib.unique (lib.concatLists (lib.attrValues vhostNics)));
  };

  services.nixosShellVmManager = {
    enable = true;
    maxConcurrentBuilds = 1;
    persistentDirectory = "/persist/vm-persists";
    instances = lib.listToAttrs (map mkInstance keptVms);
  };

  # Host auto-upgrade builds new VM images and admits them as
  # host-generation candidates, but nixos-shell-vm-manager intentionally does
  # not restart a running guest on its own. Roll out those candidates on a
  # timer so k3s (and the rest of the guest closure) updates automatically;
  # the manager still performs its normal health-gated promotion and rollback.
  systemd.services.k3s-vm-auto-rollout = lib.mkIf (autoRolloutInstances != [ ]) {
    description = "Roll out admitted host-generation VM candidates";
    path = [
      config.system.build.nixosShellVmManagerOperatorCommands
      pkgs.systemd
      pkgs.jq
      pkgs.coreutils
    ];
    serviceConfig = {
      Type = "oneshot";
      User = "root";
      Nice = 10;
      TimeoutStartSec = "1200s";
    };
    script = ''
      ${builtins.readFile ./k3s-vm-auto-rollout.sh}
    '';
    scriptArgs = lib.concatMapStringsSep " " lib.escapeShellArg autoRolloutInstances;
  };

  systemd.timers.k3s-vm-auto-rollout = lib.mkIf (autoRolloutInstances != [ ]) {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = autoRolloutSchedule;
      Persistent = true;
      AccuracySec = "30s";
      Unit = "k3s-vm-auto-rollout.service";
    };
  };

  system.build.vmImages = lib.mapAttrs (_: instance: instance.image) (
    lib.filterAttrs (_: instance: instance.enable) config.services.nixosShellVmManager.instances
  );
}
