{ hostName ? "s-router-cobalt-new" }:
let
  prodHost = hostName;
  dnsRuntime = import ./dns-runtime-addresses-cobalt.nix;
  nodeName = shortName: "esp0xdeadbeef-cobalt-${shortName}";

  logicalNode = name: {
    enterprise = "esp0xdeadbeef";
    site = "cobalt";
    inherit name;
  };

  bridgeAttach = bridge: {
    kind = "bridge";
    inherit bridge;
  };

  p2pPort =
    { link
    , adapterName
    , bridge
    , interfaceName
    ,
    }:
    {
      inherit link adapterName;
      attach = bridgeAttach bridge;
      interface = {
        name = interfaceName;
      };
    };

  uplinkPort =
    { uplink
    , bridge
    , interfaceName
    ,
    }:
    {
      external = true;
      inherit uplink;
      attach = bridgeAttach bridge;
      interface = {
        name = interfaceName;
      };
    };

  tenantPort =
    { logicalInterface
    , bridge
    , interfaceName
    , addr4 ? null
    , addr6 ? null
    ,
    }:
    {
      inherit logicalInterface;
      attach = bridgeAttach bridge;
      interface = {
        name = interfaceName;
        logical = true;
      }
      // (if addr4 == null then { } else { inherit addr4; })
      // (if addr6 == null then { } else { inherit addr6; });
    };

  mkNode = name: ports: {
    host = prodHost;
    platform = "nixos-container";
    logicalNode = logicalNode name;
    inherit ports;
  };

  persistentDhcpState = {
    persistence = {
      required = true;
      root = "/var/lib/kea";
      durabilityClass = "restart-persistent";
      stateLossHandling = "fail-closed-require-persistent-state";
    };
  };

  # AN ACCESS RESOLVER THAT RECURSES TO THE CORE SOURCES FROM ITS IDENTITY.
  #
  # This used to pin `outgoingInterfaces` to the tenant-facing addresses, so the
  # access resolver's upstream queries went to the core from e.g. 10.2.30.1. The
  # core answers (measured on the cobalt HAT 2026-12-02, host-side capture), and
  # the reply is then sent out the WAN because no hop routes back to the
  # requester's fabric address -- every public name SERVFAILs while local names
  # resolve:
  #
  #   10.1.0.40 -> 10.1.1.8:53   reaches the core; the core answers
  #   10.1.1.8  -> 10.1.0.40:53  reply leaves by cor-wan-eca (the WAN)
  #
  # FS-540 D1: the resolver's runtime identity is its
  # node-stable service identity, and that identity keeps the modelled internal
  # return path. `addressAuthority = "model-allocated-service-prefix"` gives the
  # resolver its loopback address; the fabric routes those /32s on every hop. So
  # this helper leaves the source to the model, which pins the identity for a
  # named-core upstream. Local-authority resolvers (unlock) keep their explicit
  # list.
  accessDns =
    { addresses ? [ ]
    , localRecords ? [ ]
    ,
    }:
    {
      inherit localRecords;
    };

  localDns = addresses: records: {
    forwarders = [ ];
    outgoingInterfaces = addresses;
    roles.recursion.outgoingInterfaces = addresses;
    localZones = [
      {
        name = "lan.";
        type = "static";
      }
    ];
    localRecords = records;
    upstreamResolvers = [
      {
        dst = "10.2.60.1";
        scope = "local-access";
        source = "router-self";
      }
    ];
  };

  unlockDns = addresses: {
    forwarders = [ ];
    outgoingInterfaces = addresses;
    roles.recursion.outgoingInterfaces = addresses;
    localZones = [
      {
        name = "unlock.home.arpa.";
        type = "static";
      }
    ];
    localRecords = [
      {
        name = "tang.unlock.home.arpa.";
        a = [ "10.2.90.10" ];
        aaaa = [ "fd42:dead:beef:290::10" ];
      }
    ];
  };

  protectedReservationSource = sourceFile: {
    schema = "gamp-protected-reservation-set-v1";
    sourceClass = "protected";
    inherit sourceFile;
  };

  cobaltReservations = import ./cobalt-reservations.nix;

  reservationsFor =
    vlan:
    builtins.map
      (
        deviceId:
        let
          device = cobaltReservations.${deviceId};
        in
        {
          id = deviceId;
          ipv4 = {
            hostOffset = device.scopes.${vlan};
          };
          macSource = {
            accepted = true;
            purpose = "static-dhcp-reservation";
            sourceClass = "protected";
            source = "protected-inventory";
            secretRef = deviceId;
          };
        }
        // (if device ? hostname && device.hostname != null then { hostname = device.hostname; } else { })
      )
      (
        builtins.filter (deviceId: cobaltReservations.${deviceId}.scopes ? ${vlan}) (
          builtins.attrNames cobaltReservations
        )
      );

  dhcp4Advertisement =
    { tenant
    , interface
    , subnet
    , poolStart
    , poolEnd
    , router
    , leaseStatePath
    , reservations ? null
    , reservationSource ? null
    ,
    }:
    {
      inherit interface;
      id = tenant;
      inherit subnet;
      pool = {
        start = poolStart;
        end = poolEnd;
      };
      inherit router;
      dnsServers = [ router ];
      leaseState.path = leaseStatePath;
    }
    // (if reservations == null then { } else { inherit reservations; })
    // (if reservationSource == null then { } else { inherit reservationSource; });

  slaacRa = interface: {
    enabled = true;
    inherit interface;
    rdnss = [ "router-self" ];
    managed = false;
    otherConfig = false;
    onLink = true;
    autonomous = true;
  };

  coreUpstreamLink = "p2p-core-upstream-selector";
  coreVpnOnyxUpstreamLink = "p2p-core-vpn-onyx-upstream-selector";
  coreVpnOpalUpstreamLink = "p2p-core-vpn-opal-upstream-selector";
  coreGarnetUpstreamLink = "p2p-core-vpn-garnet-cobalt-upstream-selector";
  upstreamPolicyClientsLink = "p2p-policy-upstream-selector--access-access-clients--uplink-wan";
  upstreamPolicyIotSrvLink = "p2p-policy-upstream-selector--access-access-iot-srv--uplink-wan";
  policyDownstreamClientsLink = "p2p-downstream-selector-policy--access-access-clients";
  policyDownstreamDmzLink = "p2p-downstream-selector-policy--access-access-dmz";
  policyDownstreamIotSrvLink = "p2p-downstream-selector-policy--access-access-iot-srv";
  downstreamAccessClientsLink = "p2p-access-clients-downstream-selector";
  upstreamPolicySvcLink = "p2p-policy-upstream-selector--access-access-svc--uplink-wan";
  policyDownstreamSvcLink = "p2p-downstream-selector-policy--access-access-svc";
  downstreamAccessSvcLink = "p2p-access-svc-downstream-selector";
  downstreamAccessDmzLink = "p2p-access-dmz-downstream-selector";
  downstreamAccessIotSrvLink = "p2p-access-iot-srv-downstream-selector";
  upstreamPolicyIotLink = "p2p-policy-upstream-selector--access-access-iot--uplink-wan";
  policyDownstreamIotLink = "p2p-downstream-selector-policy--access-access-iot";
  downstreamAccessIotLink = "p2p-access-iot-downstream-selector";
  # FS-370: access-clients-vpn is a multi-uplink access (onyx, opal); one lane per uplink.
  upstreamPolicyClientsVpnOnyxLink = "p2p-policy-upstream-selector--access-access-clients-vpn--uplink-onyx";
  upstreamPolicyClientsVpnOpalLink = "p2p-policy-upstream-selector--access-access-clients-vpn--uplink-opal";
  policyDownstreamClientsVpnLink = "p2p-downstream-selector-policy--access-access-clients-vpn";
  downstreamAccessClientsVpnLink = "p2p-access-clients-vpn-downstream-selector";
  policyDownstreamUnlockLink = "p2p-downstream-selector-policy--access-access-unlock";
  downstreamAccessUnlockLink = "p2p-access-unlock-downstream-selector";
  upstreamPolicyMgmtLink = "p2p-policy-upstream-selector--access-access-mgmt--uplink-wan";
  policyDownstreamMgmtLink = "p2p-downstream-selector-policy--access-access-mgmt";
  downstreamAccessMgmtLink = "p2p-access-mgmt-downstream-selector";

  core =
    (mkNode "core" {
      upstream-selector = p2pPort {
        link = coreUpstreamLink;
        adapterName = "cb-core-us";
        bridge = "rt-core-upstream-selector";
        interfaceName = "ens3";
      };

      wan = uplinkPort {
        uplink = "wan";
        bridge = "br-cobalt-wan";
        interfaceName = "wan";
      };
    })
    // {
      services = {
        dns = {
          # FS-540: the provider's resolver address is a
          # runtime fact. The DNS renderer materializes this file into unbound's
          # forwarding zones at boot (`dns-provider-forwarders.service`), so the
          # model names WHERE the upstream is published, never the address.
          # Static provider-DNS mode: the host SOPS secret or the HAT fixture
          # supplies this file/value (no WAN ipv4.usePeerDns selection), and
          # the core must use that configured value exactly.
          dnsFile = "/run/secrets/isp-dns";
          allowFrom = [
            dnsRuntime.requesters.access-clients.clientIpv4
            dnsRuntime.requesters.access-clients.clientIpv6
            dnsRuntime.requesters.access-svc.clientIpv4
            dnsRuntime.requesters.access-svc.clientIpv6
            "${dnsRuntime.requesters.access-iot-srv.ipv4}/32"
            "${dnsRuntime.requesters.access-iot-srv.ipv6}/128"
            "${dnsRuntime.requesters.access-iot.ipv4}/32"
            "${dnsRuntime.requesters.access-iot.ipv6}/128"
            "${dnsRuntime.requesters.access-clients-vpn.ipv4}/32"
            "${dnsRuntime.requesters.access-clients-vpn.ipv6}/128"
          ];
        };
      };
    };

  upstreamSelector = mkNode "upstream-selector" {
    core = p2pPort {
      link = coreUpstreamLink;
      adapterName = "cb-us-core";
      bridge = "rt-core-upstream-selector";
      interfaceName = "core";
    };

    core-vpn-onyx = p2pPort {
      link = coreVpnOnyxUpstreamLink;
      adapterName = "cb-us-cvo";
      bridge = "rt-core-vpn-onyx-upstream-selector";
      interfaceName = "core-vpn-onyx";
    };

    core-vpn-opal = p2pPort {
      link = coreVpnOpalUpstreamLink;
      adapterName = "cb-us-cvo2";
      bridge = "rt-core-vpn-opal-upstream-selector";
      interfaceName = "core-vpn-opal";
    };

    core-vpn-garnet-cobalt = p2pPort {
      link = coreGarnetUpstreamLink;
      adapterName = "cb-us-cne";
      bridge = "rt-core-vpn-garnet-cobalt-upstream-selector";
      interfaceName = "core-vpn-garnet-cobalt";
    };

    policy-clients-garnet = p2pPort {
      link = "p2p-policy-upstream-selector--access-access-clients--uplink-garnet";
      adapterName = "cb-us-p12";
      bridge = "rt-upstream-policy-clients-garnet";
      interfaceName = "policy-clients-garnet";
    };

    policy-clients = p2pPort {
      link = upstreamPolicyClientsLink;
      adapterName = "cb-us-p2";
      bridge = "rt-upstream-policy-clients";
      interfaceName = "policy-clients";
    };

    policy-svc = p2pPort {
      link = upstreamPolicySvcLink;
      adapterName = "cb-us-p1";
      bridge = "rt-upstream-policy-svc";
      interfaceName = "policy-svc";
    };

    policy-iot-srv = p2pPort {
      link = upstreamPolicyIotSrvLink;
      adapterName = "cb-us-p7";
      bridge = "rt-upstream-policy-iot-srv";
      interfaceName = "policy";
    };

    policy-iot = p2pPort {
      link = upstreamPolicyIotLink;
      adapterName = "cb-us-p8";
      bridge = "rt-upstream-policy-iot";
      interfaceName = "policy-iot";
    };

    policy-clients-vpn-onyx = p2pPort {
      link = upstreamPolicyClientsVpnOnyxLink;
      adapterName = "cb-us-p9";
      bridge = "rt-upstream-policy-clients-vpn";
      interfaceName = "policy-clients-vpn-onyx";
    };

    policy-clients-vpn-opal = p2pPort {
      link = upstreamPolicyClientsVpnOpalLink;
      adapterName = "cb-us-p9b";
      bridge = "rt-upstream-policy-clients-vpn";
      interfaceName = "policy-clients-vpn-opal";
    };

    policy-mgmt = p2pPort {
      link = upstreamPolicyMgmtLink;
      adapterName = "cb-us-p10";
      bridge = "rt-upstream-policy-mgmt";
      interfaceName = "policy-mgmt";
    };



  };

  policy = mkNode "policy" {
    # The overlay lane: clients reach the cross-site garnet overlay through
    # their own policy/upstream-selector port, separate from their WAN lane.
    "p2p-policy-upstream-selector--access-access-clients--uplink-garnet" = p2pPort {
      link = "p2p-policy-upstream-selector--access-access-clients--uplink-garnet";
      adapterName = "cb-p-us12";
      bridge = "rt-upstream-policy-clients-garnet";
      interfaceName = "upstream-clients-garnet";
    };

    upstream-svc = p2pPort {
      link = upstreamPolicySvcLink;
      adapterName = "cb-p-us1";
      bridge = "rt-upstream-policy-svc";
      interfaceName = "upstream-svc";
    };

    upstream-clients = p2pPort {
      link = upstreamPolicyClientsLink;
      adapterName = "cb-p-us2";
      bridge = "rt-upstream-policy-clients";
      interfaceName = "upstream-clients";
    };

    upstream-iot-srv = p2pPort {
      link = upstreamPolicyIotSrvLink;
      adapterName = "cb-p-us7";
      bridge = "rt-upstream-policy-iot-srv";
      interfaceName = "upstream-iot-srv";
    };

    upstream-iot = p2pPort {
      link = upstreamPolicyIotLink;
      adapterName = "cb-p-us8";
      bridge = "rt-upstream-policy-iot";
      interfaceName = "upstream-iot";
    };

    upstream-clients-vpn-onyx = p2pPort {
      link = upstreamPolicyClientsVpnOnyxLink;
      adapterName = "cb-p-us9";
      bridge = "rt-upstream-policy-clients-vpn";
      interfaceName = "upstream-clients-vpn-onyx";
    };

    upstream-clients-vpn-opal = p2pPort {
      link = upstreamPolicyClientsVpnOpalLink;
      adapterName = "cb-p-us9b";
      bridge = "rt-upstream-policy-clients-vpn";
      interfaceName = "upstream-clients-vpn-opal";
    };

    upstream-mgmt = p2pPort {
      link = upstreamPolicyMgmtLink;
      adapterName = "cb-p-us10";
      bridge = "rt-upstream-policy-mgmt";
      interfaceName = "upstream-mgmt";
    };




    downstream-svc = p2pPort {
      link = policyDownstreamSvcLink;
      adapterName = "cb-p-ds1";
      bridge = "rt-policy-downstream-svc";
      interfaceName = "downstream-svc";
    };

    downstream-clients = p2pPort {
      link = policyDownstreamClientsLink;
      adapterName = "cb-p-ds2";
      bridge = "rt-policy-downstream-clients";
      interfaceName = "downstream-clients";
    };

    downstream-dmz = p2pPort {
      link = policyDownstreamDmzLink;
      adapterName = "cb-p-ds3";
      bridge = "rt-policy-downstream-dmz";
      interfaceName = "downstream-dmz";
    };

    downstream-iot-srv = p2pPort {
      link = policyDownstreamIotSrvLink;
      adapterName = "cb-p-ds7";
      bridge = "rt-policy-downstream-iot-srv";
      interfaceName = "downstr-iot-srv";
    };

    downstream-iot = p2pPort {
      link = policyDownstreamIotLink;
      adapterName = "cb-p-ds8";
      bridge = "rt-policy-downstream-iot";
      interfaceName = "downstr-iot";
    };

    downstream-clients-vpn = p2pPort {
      link = policyDownstreamClientsVpnLink;
      adapterName = "cb-p-ds9";
      bridge = "rt-policy-downstream-clients-vpn";
      interfaceName = "downstr-clients-vpn";
    };

    downstream-unlock = p2pPort {
      link = policyDownstreamUnlockLink;
      adapterName = "cb-p-ds4";
      bridge = "rt-policy-downstream-unlock";
      interfaceName = "downstream-unlock";
    };

    downstream-mgmt = p2pPort {
      link = policyDownstreamMgmtLink;
      adapterName = "cb-p-ds10";
      bridge = "rt-policy-downstream-mgmt";
      interfaceName = "downstream-mgmt";
    };
  };

  downstreamSelector = mkNode "downstream-selector" {
    policy-svc = p2pPort {
      link = policyDownstreamSvcLink;
      adapterName = "cb-ds-p1";
      bridge = "rt-policy-downstream-svc";
      interfaceName = "policy-svc";
    };

    policy-clients = p2pPort {
      link = policyDownstreamClientsLink;
      adapterName = "cb-ds-p2";
      bridge = "rt-policy-downstream-clients";
      interfaceName = "policy-clients";
    };

    policy-dmz = p2pPort {
      link = policyDownstreamDmzLink;
      adapterName = "cb-ds-p3";
      bridge = "rt-policy-downstream-dmz";
      interfaceName = "policy-dmz";
    };

    policy-iot-srv = p2pPort {
      link = policyDownstreamIotSrvLink;
      adapterName = "cb-ds-p7";
      bridge = "rt-policy-downstream-iot-srv";
      interfaceName = "policy-iot-srv";
    };

    policy-iot = p2pPort {
      link = policyDownstreamIotLink;
      adapterName = "cb-ds-p8";
      bridge = "rt-policy-downstream-iot";
      interfaceName = "policy-iot";
    };

    policy-clients-vpn = p2pPort {
      link = policyDownstreamClientsVpnLink;
      adapterName = "cb-ds-p9";
      bridge = "rt-policy-downstream-clients-vpn";
      interfaceName = "policy-clients-vpn";
    };

    policy-unlock = p2pPort {
      link = policyDownstreamUnlockLink;
      adapterName = "cb-ds-p4";
      bridge = "rt-policy-downstream-unlock";
      interfaceName = "policy-unlock";
    };

    policy-mgmt = p2pPort {
      link = policyDownstreamMgmtLink;
      adapterName = "cb-ds-p10";
      bridge = "rt-policy-downstream-mgmt";
      interfaceName = "policy-mgmt";
    };

    access-svc = p2pPort {
      link = downstreamAccessSvcLink;
      adapterName = "cb-ds-a1";
      bridge = "rt-downstream-access-svc";
      interfaceName = "access-svc";
    };

    access-clients = p2pPort {
      link = downstreamAccessClientsLink;
      adapterName = "cb-ds-a2";
      bridge = "rt-downstream-access-clients";
      interfaceName = "access-clients";
    };

    access-dmz = p2pPort {
      link = downstreamAccessDmzLink;
      adapterName = "cb-ds-a3";
      bridge = "rt-downstream-access-dmz";
      interfaceName = "access-dmz";
    };

    access-iot-srv = p2pPort {
      link = downstreamAccessIotSrvLink;
      adapterName = "cb-ds-a7";
      bridge = "rt-downstream-access-iot-srv";
      interfaceName = "access-iot-srv";
    };

    access-iot = p2pPort {
      link = downstreamAccessIotLink;
      adapterName = "cb-ds-a8";
      bridge = "rt-downstream-access-iot";
      interfaceName = "access-iot";
    };

    access-clients-vpn = p2pPort {
      link = downstreamAccessClientsVpnLink;
      adapterName = "cb-ds-a9";
      bridge = "rt-downstream-access-clients-vpn";
      interfaceName = "access-clients-vpn";
    };

    access-unlock = p2pPort {
      link = downstreamAccessUnlockLink;
      adapterName = "cb-ds-a4";
      bridge = "rt-downstream-access-unlock";
      interfaceName = "access-unlock";
    };

    access-mgmt = p2pPort {
      link = downstreamAccessMgmtLink;
      adapterName = "cb-ds-a5";
      bridge = "rt-downstream-access-mgmt";
      interfaceName = "access-mgmt";
    };
  };

  accessClients =
    (mkNode "access-clients" {
      transit-downstream-selector = p2pPort {
        link = downstreamAccessClientsLink;
        adapterName = "cb-a2-ds";
        bridge = "rt-downstream-access-clients";
        interfaceName = "access-clients";
      };

      tenant-cobalt-clients = tenantPort {
        logicalInterface = "tenant-cobalt-clients";
        # The host terminates cobalt-clients on `vlan30` (cobalt-bridges.nix),
        # which is also the AP clients bridge. Keeping the tenant port on a
        # separate renderer transit bridge `clients` split VLAN 30 into two
        # unconnected L2 domains: wifi clients on vlan30 had no gateway, and
        # ap-plane-anchors' move of the veth was undone by networkd's rendered
        # 40-<veth>.network (Bridge=clients). Use the host's bridge directly.
        bridge = "vlan30";
        interfaceName = "clients";
        addr4 = "10.2.30.1/24";
        addr6 = "fd42:dead:beef:230::1/64";
      };
    })
    // {
      statePolicy = persistentDhcpState;

      services = {
        dns = accessDns {
          addresses = [
            dnsRuntime.requesters.access-clients.ipv4
            dnsRuntime.requesters.access-clients.ipv6
          ];
        };
      };

      advertisements = {
        dhcp4 = {
          tenant-cobalt-clients = dhcp4Advertisement {
            tenant = "cobalt-clients";
            interface = "tenant-cobalt-clients";
            subnet = "10.2.30.0/24";
            poolStart = "10.2.30.100";
            poolEnd = "10.2.30.200";
            router = "10.2.30.1";
            leaseStatePath = "/var/lib/kea/clients.leases";
            reservations = reservationsFor "cobalt-clients";
            reservationSource = protectedReservationSource "/run/secrets/devices/";
          };
        };

        ipv6Ra = {
          tenant-cobalt-clients = slaacRa "tenant-cobalt-clients";
        };
      };
    };
  accessSvc =
    (mkNode "access-svc" {
      transit-downstream-selector = p2pPort {
        link = downstreamAccessSvcLink;
        adapterName = "cb-a1-ds";
        bridge = "rt-downstream-access-svc";
        interfaceName = "access-svc";
      };

      tenant-cobalt-svc = tenantPort {
        logicalInterface = "tenant-cobalt-svc";
        bridge = "svc";
        interfaceName = "svc";
        addr4 = "10.2.20.1/24";
        addr6 = "fd42:dead:beef:220::1/64";
      };
    })
    // {
      statePolicy = persistentDhcpState;

      services = {
        dns = accessDns {
          addresses = [
            dnsRuntime.requesters.access-svc.ipv4
            dnsRuntime.requesters.access-svc.ipv6
          ];
        };
      };

      advertisements = {
        dhcp4 = {
          tenant-cobalt-svc = dhcp4Advertisement {
            tenant = "cobalt-svc";
            interface = "tenant-cobalt-svc";
            subnet = "10.2.20.0/24";
            poolStart = "10.2.20.100";
            poolEnd = "10.2.20.200";
            router = "10.2.20.1";
            leaseStatePath = "/var/lib/kea/svc.leases";
            reservationSource = protectedReservationSource "/run/secrets/devices/";
          };
        };

        ipv6Ra = {
          tenant-cobalt-svc = slaacRa "tenant-cobalt-svc";
        };
      };
    };

  accessDmz =
    (mkNode "access-dmz" {
      transit-downstream-selector = p2pPort {
        link = downstreamAccessDmzLink;
        adapterName = "cb-a3-ds";
        bridge = "rt-downstream-access-dmz";
        interfaceName = "access-dmz";
      };

      tenant-cobalt-dmz = tenantPort {
        logicalInterface = "tenant-cobalt-dmz";
        bridge = "dmz";
        interfaceName = "dmz";
        addr4 = "10.2.60.1/24";
        addr6 = "fd42:dead:beef:260::1/64";
      };
    })
    // {
      statePolicy = persistentDhcpState;

      services = {
        dns =
          localDns
            [
              dnsRuntime.requesters.access-dmz.ipv4
              dnsRuntime.requesters.access-dmz.ipv6
            ]
            [ ];
      };

      advertisements = {
        dhcp4 = {
          tenant-cobalt-dmz = dhcp4Advertisement {
            tenant = "cobalt-dmz";
            interface = "tenant-cobalt-dmz";
            subnet = "10.2.60.0/24";
            poolStart = "10.2.60.20";
            poolEnd = "10.2.60.200";
            router = "10.2.60.1";
            leaseStatePath = "/var/lib/kea/dmz.leases";
          };
        };

        ipv6Ra = {
          tenant-cobalt-dmz = slaacRa "tenant-cobalt-dmz";
        };
      };
    };

  accessIotSrv =
    (mkNode "access-iot-srv" {
      transit-downstream-selector = p2pPort {
        link = downstreamAccessIotSrvLink;
        adapterName = "cb-a7-ds";
        bridge = "rt-downstream-access-iot-srv";
        interfaceName = "access-iot-srv";
      };

      tenant-cobalt-iot-srv = tenantPort {
        logicalInterface = "tenant-cobalt-iot-srv";
        bridge = "iot-srv";
        interfaceName = "iot-srv";
        addr4 = "10.2.51.1/24";
        addr6 = "fd42:dead:beef:251::1/64";
      };
    })
    // {
      statePolicy = persistentDhcpState;

      services = {
        dns = accessDns {
          addresses = [
            dnsRuntime.requesters.access-iot-srv.ipv4
            dnsRuntime.requesters.access-iot-srv.ipv6
          ];
        };
      };

      advertisements = {
        dhcp4 = {
          tenant-cobalt-iot-srv = dhcp4Advertisement {
            tenant = "cobalt-iot-srv";
            interface = "tenant-cobalt-iot-srv";
            subnet = "10.2.51.0/24";
            poolStart = "10.2.51.100";
            poolEnd = "10.2.51.200";
            router = "10.2.51.1";
            leaseStatePath = "/var/lib/kea/iot-srv.leases";
          };
        };

        ipv6Ra = {
          tenant-cobalt-iot-srv = slaacRa "tenant-cobalt-iot-srv";
        };
      };
    };

  accessIot =
    (mkNode "access-iot" {
      transit-downstream-selector = p2pPort {
        link = downstreamAccessIotLink;
        adapterName = "cb-a8-ds";
        bridge = "rt-downstream-access-iot";
        interfaceName = "access-iot";
      };

      tenant-cobalt-iot = tenantPort {
        logicalInterface = "tenant-cobalt-iot";
        bridge = "iot";
        interfaceName = "iot";
        addr4 = "10.2.50.1/24";
        addr6 = "fd42:dead:beef:250::1/64";
      };
    })
    // {
      statePolicy = persistentDhcpState;

      services = {
        dns = accessDns {
          addresses = [
            dnsRuntime.requesters.access-iot.ipv4
            dnsRuntime.requesters.access-iot.ipv6
          ];
        };
      };

      advertisements = {
        dhcp4 = {
          tenant-cobalt-iot = dhcp4Advertisement {
            tenant = "cobalt-iot";
            interface = "tenant-cobalt-iot";
            subnet = "10.2.50.0/24";
            poolStart = "10.2.50.100";
            poolEnd = "10.2.50.200";
            router = "10.2.50.1";
            leaseStatePath = "/var/lib/kea/iot.leases";
            reservations = reservationsFor "cobalt-iot";
            reservationSource = protectedReservationSource "/run/secrets/devices/";
          };
        };

        ipv6Ra = {
          tenant-cobalt-iot = slaacRa "tenant-cobalt-iot";
        };
      };
    };

  accessClientsVpn =
    (mkNode "access-clients-vpn" {
      transit-downstream-selector = p2pPort {
        link = downstreamAccessClientsVpnLink;
        adapterName = "cb-a9-ds";
        bridge = "rt-downstream-access-clients-vpn";
        interfaceName = "access-clients-vpn";
      };

      tenant-cobalt-clients-vpn = tenantPort {
        logicalInterface = "tenant-cobalt-clients-vpn";
        bridge = "clients-vpn";
        interfaceName = "clients-vpn";
        addr4 = "10.2.31.1/24";
        addr6 = "fd42:dead:beef:231::1/64";
      };
    })
    // {
      statePolicy = persistentDhcpState;

      services = {
        dns = accessDns {
          addresses = [
            dnsRuntime.requesters.access-clients-vpn.ipv4
            dnsRuntime.requesters.access-clients-vpn.ipv6
          ];
        };
      };

      advertisements = {
        dhcp4 = {
          tenant-cobalt-clients-vpn = dhcp4Advertisement {
            tenant = "cobalt-clients-vpn";
            interface = "tenant-cobalt-clients-vpn";
            subnet = "10.2.31.0/24";
            poolStart = "10.2.31.100";
            poolEnd = "10.2.31.200";
            router = "10.2.31.1";
            leaseStatePath = "/var/lib/kea/clients-vpn.leases";
            reservationSource = protectedReservationSource "/run/secrets/devices/";
          };
        };

        ipv6Ra = {
          tenant-cobalt-clients-vpn = slaacRa "tenant-cobalt-clients-vpn";
        };
      };
    };

  accessUnlock =
    (mkNode "access-unlock" {
      transit-downstream-selector = p2pPort {
        link = downstreamAccessUnlockLink;
        adapterName = "cb-au-ds";
        bridge = "rt-downstream-access-unlock";
        interfaceName = "access-unlock";
      };

      tenant-cobalt-unlock = tenantPort {
        logicalInterface = "tenant-cobalt-unlock";
        bridge = "unlock";
        interfaceName = "unlock";
        addr4 = "10.2.90.1/24";
        addr6 = "fd42:dead:beef:290::1/64";
      };
    })
    // {
      statePolicy = persistentDhcpState;

      services = {
        dns = unlockDns [
          dnsRuntime.requesters.access-unlock.ipv4
          dnsRuntime.requesters.access-unlock.ipv6
        ];
      };

      advertisements = {
        dhcp4 = {
          tenant-cobalt-unlock = dhcp4Advertisement {
            tenant = "cobalt-unlock";
            interface = "tenant-cobalt-unlock";
            subnet = "10.2.90.0/24";
            poolStart = "10.2.90.100";
            poolEnd = "10.2.90.200";
            router = "10.2.90.1";
            leaseStatePath = "/var/lib/kea/unlock.leases";
          };
        };

        ipv6Ra = {
          tenant-cobalt-unlock = slaacRa "tenant-cobalt-unlock";
        };
      };
    };

  accessMgmt =
    (mkNode "access-mgmt" {
      transit-downstream-selector = p2pPort {
        link = downstreamAccessMgmtLink;
        adapterName = "cb-am-ds";
        bridge = "rt-downstream-access-mgmt";
        interfaceName = "access-mgmt";
      };

      tenant-cobalt-mgmt = tenantPort {
        logicalInterface = "tenant-cobalt-mgmt";
        bridge = "mgmt";
        interfaceName = "mgmt";
        addr4 = "10.2.10.1/24";
        addr6 = "fd42:dead:beef:210::1/64";
      };
    })
    // {
      statePolicy = persistentDhcpState;

      services = {
        dns = accessDns {
          addresses = [
            dnsRuntime.requesters.access-mgmt.ipv4
            dnsRuntime.requesters.access-mgmt.ipv6
          ];
        };
      };

      advertisements = {
        dhcp4 = {
          tenant-cobalt-mgmt = dhcp4Advertisement {
            tenant = "cobalt-mgmt";
            interface = "tenant-cobalt-mgmt";
            subnet = "10.2.10.0/24";
            poolStart = "10.2.10.100";
            poolEnd = "10.2.10.200";
            router = "10.2.10.1";
            leaseStatePath = "/var/lib/kea/mgmt.leases";
          };
        };

        ipv6Ra = {
          tenant-cobalt-mgmt = slaacRa "tenant-cobalt-mgmt";
        };
      };
    };

  vpnOnyx = mkNode "core-vpn-onyx" {
    upstream-selector = p2pPort {
      link = coreVpnOnyxUpstreamLink;
      adapterName = "cb-cvo-us";
      bridge = "rt-core-vpn-onyx-upstream-selector";
      interfaceName = "upstream-selector";
    };

    onyx = uplinkPort {
      uplink = "onyx";
      bridge = "br-onyx";
      interfaceName = "onyx";
    };

    tenant-cobalt-iot-srv = tenantPort {
      logicalInterface = "tenant-cobalt-iot-srv";
      bridge = "iot-srv";
      interfaceName = "iot-srv";
    };
  };

  vpnOpal = mkNode "core-vpn-opal" {
    upstream-selector = p2pPort {
      link = coreVpnOpalUpstreamLink;
      adapterName = "cb-cvo2-us";
      bridge = "rt-core-vpn-opal-upstream-selector";
      interfaceName = "upstream-selector";
    };

    opal = uplinkPort {
      uplink = "opal";
      bridge = "br-opal";
      interfaceName = "opal";
    };

    tenant-cobalt-iot-srv = tenantPort {
      logicalInterface = "tenant-cobalt-iot-srv";
      bridge = "iot-srv";
      interfaceName = "iot-srv";
    };
  };

  coreGarnet = mkNode "core-vpn-garnet-cobalt" {
    upstream-selector = p2pPort {
      link = coreGarnetUpstreamLink;
      adapterName = "cb-cne-us";
      bridge = "rt-core-vpn-garnet-cobalt-upstream-selector";
      interfaceName = "upstream-selector";
    };

    # FS-255: the overlay terminator's egress-facing host surface is the
    # carriage attachment named by transport.overlays.garnet.underlayAccess.
    # It is a port on the cobalt-iot-srv access LAN, exactly as onyx/opal model
    # theirs; it carries the tunnel's underlay reachability and no exit
    # authority.
    tenant-cobalt-iot-srv = tenantPort {
      logicalInterface = "tenant-cobalt-iot-srv";
      bridge = "iot-srv";
      interfaceName = "iot-srv";
    };
  };
in
{
  schemaVersion = 1;

  endpoints = {
    cobalt-svc-dns = {
      ipv4 = [ dnsRuntime.requesters.access-svc.ipv4 ];
      ipv6 = [ dnsRuntime.requesters.access-svc.ipv6 ];
    };

    cobalt-clients-dns = {
      ipv4 = [ dnsRuntime.requesters.access-clients.ipv4 ];
      ipv6 = [ dnsRuntime.requesters.access-clients.ipv6 ];
    };

    cobalt-dmz-dns = {
      ipv4 = [ dnsRuntime.requesters.access-dmz.ipv4 ];
      ipv6 = [ dnsRuntime.requesters.access-dmz.ipv6 ];
    };

    cobalt-iot-srv-dns = {
      ipv4 = [ dnsRuntime.requesters.access-iot-srv.ipv4 ];
      ipv6 = [ dnsRuntime.requesters.access-iot-srv.ipv6 ];
    };

    cobalt-iot-dns = {
      ipv4 = [ dnsRuntime.requesters.access-iot.ipv4 ];
      ipv6 = [ dnsRuntime.requesters.access-iot.ipv6 ];
    };

    cobalt-clients-vpn-dns = {
      ipv4 = [ dnsRuntime.requesters.access-clients-vpn.ipv4 ];
      ipv6 = [ dnsRuntime.requesters.access-clients-vpn.ipv6 ];
    };

    cobalt-mgmt-dns = {
      ipv4 = [ dnsRuntime.requesters.access-mgmt.ipv4 ];
      ipv6 = [ dnsRuntime.requesters.access-mgmt.ipv6 ];
    };

    cobalt-unlock-dns = {
      ipv4 = [ dnsRuntime.requesters.access-unlock.ipv4 ];
      ipv6 = [ dnsRuntime.requesters.access-unlock.ipv6 ];
    };

    s-nebula-cobalt-lighthouse = {
      ipv4 = [ "10.2.20.2" ];
    };
  };

  contextProfiles = {
    schema = "gamp-workload-context-profile-v1";
    contexts = {
      private = { namespace = "ctx-private"; vlan = 75; overlay = "garnet"; domainSecretKey = "private_domain"; storageGi = 20; psa = "restricted"; egress = "proxy"; backup = { enabled = true; encrypted = true; target = "nas"; retentionDays = 14; }; };
      business = { namespace = "ctx-business"; vlan = 76; overlay = "garnet"; domainSecretKey = "business_domain"; storageGi = 10; psa = "restricted"; egress = "proxy"; backup = { enabled = true; encrypted = true; target = "nas"; retentionDays = 14; }; };
      shared-profiles = { namespace = "ctx-shared-profiles"; vlan = 77; overlay = "garnet"; domainSecretKey = "shared_profiles_domain"; storageGi = 5; psa = "restricted"; egress = "proxy"; backup = { enabled = true; encrypted = true; target = "nas"; retentionDays = 14; }; };
      operator = { namespace = "ctx-operator"; vlan = 78; overlay = "garnet"; domainSecretKey = "operator_domain"; storageGi = 10; psa = "restricted"; egress = "proxy"; backup = { enabled = true; encrypted = true; target = "nas"; retentionDays = 14; }; };
      client = { namespace = "ctx-client"; namespaceTemplate = "ctx-client-{id}"; vlan = 79; overlay = "garnet"; domainSecretKey = "client_domain"; storageGi = 10; psa = "restricted"; egress = "proxy"; backup = { enabled = true; encrypted = true; target = "nas"; retentionDays = 14; }; };
    };
    clientContexts = [ ];
    ingress = { namespace = "ctx-ingress"; serviceAccount = "ctx-ingress-gateway"; };
    egress = { namespace = "ctx-egress"; service = "egress-proxy"; port = 3128; allowlistSecret = "context-egress-allowlist"; };
    backup = { namespace = "ctx-backup"; target = "nas-encrypted"; offsite = "offsite-encrypted"; noLiveCrossSiteCifs = true; };
  };
  deployment = {
    hosts = {
      ${prodHost} = {
        wanUplink = "upstream-core";

        hostManagement = {
          logicalInterface = "vlan10";
          link = {
            kind = "bridge";
            name = "mgmt";
          };
          addressAcquisition = {
            ipv4 = "dhcp";
            ipv6 = "disabled";
            acceptRA = false;
            useDns = false;
            defaultRoute = true;
          };
        };

        uplinks = {
          upstream-core = {
            mode = "vlan";
            vlan = 300;
            parent = "eth1";
            bridge = "br-cobalt-wan";
            ipv4 = {
              enable = true;
              dhcp = true;
              method = "dhcp";
              # Provider-facing identity: key the lease on the cloned WAN MAC
              # (chaddr) and do not announce a hostname or DHCP client-id
              # (the provider CPE sends none of those). systemd-networkd always
              # sends a client-id, so use udhcpc (-C) instead.
              dhcpClient = "udhcpc";
              sendHostname = false;
              # Request the DNS option (6) from the provider so the resolver
              # can bootstrap its root trust anchor off the provider DNS.
              dhcpOptions = [ "dns" ];
              # Clone the CPE's WAN MAC so the lease stays keyed on the same
              # hardware address as the original router. The MAC lives in SOPS,
              # not the public inventory.
              macSecretFile = "/run/secrets/cobalt-wan-mac";
            };
          };

          onyx = {
            bridge = "br-onyx";
            parent = "onyx-wg";
            ipv4 = {
              method = "none";
            };
            ipv6 = {
              method = "none";
              egressAuthority = true;
            };
            upstream = "onyx";
          };

          opal = {
            bridge = "br-opal";
            parent = "opal-wg";
            ipv4 = {
              method = "none";
            };
            ipv6 = {
              method = "none";
              egressAuthority = true;
            };
            upstream = "opal";
          };

          trunk = {
            # Container target: the LAN trunk is the MT7988 DSA trunk port
            # itself (mxl_lan0), not the eth0 virtio NIC that only exists
            # inside the QEMU envelope. The renderer builds br-lan-trunk and
            # the transit VLANs on this parent, so the host must NOT also
            # enslave it into br-cobalt-lan (see s-nodus cobalt-bridges.nix).
            parent = "mxl_lan0";
            bridge = "br-lan-trunk";
            mode = "trunk";
          };
        };

        transitBridges = {
          svc = {
            name = "svc";
            vlan = 20;
            parentUplink = "trunk";
          };

          # Same bridge as cobalt-bridges.nix / wifi-ap.nix: the renderer's
          # transit VLAN 30 child must land on `vlan30`, not a second bridge
          # `clients` that no AP plane sees.
          vlan30 = {
            name = "vlan30";
            vlan = 30;
            parentUplink = "trunk";
          };

          iot = {
            name = "iot";
            vlan = 50;
            parentUplink = "trunk";
          };

          iot-srv = {
            name = "iot-srv";
            vlan = 51;
            parentUplink = "trunk";
          };

          dmz = {
            name = "dmz";
            vlan = 60;
            parentUplink = "trunk";
          };

          clients-vpn = {
            name = "clients-vpn";
            vlan = 31;
            parentUplink = "trunk";
          };

          unlock = {
            name = "unlock";
            vlan = 90;
            parentUplink = "trunk";
          };

          mgmt = {
            name = "mgmt";
            vlan = 10;
            parentUplink = "trunk";
          };
        };

        bridgeNetworks = {
          rt-core-upstream-selector = { };
          rt-core-vpn-onyx-upstream-selector = { };
          rt-core-vpn-opal-upstream-selector = { };
          rt-core-vpn-garnet-cobalt-upstream-selector = { };
          rt-downstream-access-svc = { };
          rt-downstream-access-clients = { };
          rt-downstream-access-dmz = { };
          rt-downstream-access-iot-srv = { };
          rt-policy-downstream-svc = { };
          rt-policy-downstream-clients = { };
          rt-policy-downstream-dmz = { };
          rt-policy-downstream-iot-srv = { };
          rt-upstream-policy-svc = { };
          rt-upstream-policy-clients = { };
          rt-upstream-policy-clients-garnet = { };
          rt-upstream-policy-iot-srv = { };
          rt-downstream-access-iot = { };
          rt-policy-downstream-iot = { };
          rt-upstream-policy-iot = { };
          rt-downstream-access-clients-vpn = { };
          rt-policy-downstream-clients-vpn = { };
          rt-upstream-policy-clients-vpn = { };
          rt-downstream-access-unlock = { };
          rt-policy-downstream-unlock = { };
          rt-downstream-access-mgmt = { };
          rt-policy-downstream-mgmt = { };
          rt-upstream-policy-mgmt = { };
          rt-upstream-policy-mgmt-garnet = { };
          rt-upstream-policy-svc-garnet = { };
          rt-upstream-policy-dmz-garnet = { };
        };
      };
    };
  };

  realization = {
    fabricLinks = {
      "${nodeName "downstream-selector"}" = builtins.mapAttrs
        (_: port: {
          kind = "selector-fabric-link";
          link = port.link;
          transport.hostFacing = false;
        })
        downstreamSelector.ports;

      "${nodeName "upstream-selector"}" = builtins.mapAttrs
        (_: port: {
          kind = "selector-fabric-link";
          link = port.link;
          transport.hostFacing = false;
        })
        upstreamSelector.ports;
    };

    nodes = {
      ${nodeName "core"} = core;
      ${nodeName "upstream-selector"} = upstreamSelector // {
        ports = { };
      };
      ${nodeName "policy"} = policy;
      ${nodeName "downstream-selector"} = downstreamSelector // {
        ports = { };
      };
      ${nodeName "access-clients"} = accessClients;
      ${nodeName "access-svc"} = accessSvc;
      ${nodeName "access-dmz"} = accessDmz;
      ${nodeName "access-iot-srv"} = accessIotSrv;
      ${nodeName "access-iot"} = accessIot;
      ${nodeName "access-clients-vpn"} = accessClientsVpn;
      ${nodeName "access-unlock"} = accessUnlock;
      ${nodeName "access-mgmt"} = accessMgmt;
      ${nodeName "core-vpn-onyx"} = vpnOnyx;
      ${nodeName "core-vpn-opal"} = vpnOpal;
      ${nodeName "core-vpn-garnet-cobalt"} = coreGarnet;
    };
  };

  controlPlane = {
    sites = {
      esp0xdeadbeef = {
        cobalt = {
          overlays = {
            onyx = {
              provider = "wireguard";
              providerBootstrapDns = {
                # Bootstrap resolver for the WireGuard endpoint hostname before
                # the tunnel is up. Reference the site's own underlay resolver
                # ("self" = the access-iot-srv tenant gateway) rather than the
                # tunnel DNS, which is only reachable through the tunnel itself.
                forwarders = [
                  dnsRuntime.requesters.access-iot-srv.ipv4
                  dnsRuntime.requesters.access-iot-srv.ipv6
                ];
              };
              providerContract = {
                id = "onyx";
                provider = {
                  class = "commercial-imported";
                  mode = "egress-only";
                  prefixAuthority = "host-only-128";
                };
                interfaces = {
                  wan = "iot-srv";
                  lan = "up-sel";
                  vpn = "overlay-onyx";
                };
                profile = {
                  mode = "generated-peer";
                  generatedPeer = {
                    privateKeyFile = "/run/secrets/onyx-private-key";
                    addressesFile = "/run/secrets/onyx-address";
                    dnsFile = "/run/secrets/onyx-dns";
                    mtu = 1320;
                    peers = [
                      {
                        publicKeyFile = "/run/secrets/onyx-public-key";
                        endpointFile = "/run/secrets/onyx-endpoint";
                        presharedKeyFile = "/run/secrets/onyx-preshared-key";
                        allowedIPs = [
                          "0.0.0.0/0"
                          "::/0"
                        ];
                        persistentKeepalive = 15;
                      }
                    ];
                  };
                };
                runtime = {
                  uuidFile = "/run/network-renderer-wireguard/onyx.uuid";
                  generatedConfigPath = "/run/network-renderer-wireguard/onyx.conf";
                };
                lan = {
                  ipv4.address = "10.1.1.2/32";
                  ipv6.address = "fd42:dead:beef:2900::2/128";
                };
                wan = {
                  ipv4.method = "auto";
                  ipv6.method = "auto";
                };
                dns.mode = "default";
                firewall.mode = null;
                nat = {
                  ipv4 = {
                    enable = true;
                    sourceCidrs = [ "10.2.31.0/24" ];
                  };
                  ipv6 = {
                    enable = true;
                    sourceCidrs = [ "fd42:dead:beef:231::/64" ];
                  };
                };
                publicIngress = [ ];
                portForwards = [ ];
                services = {
                  dhcp4.enable = false;
                  ra.enable = false;
                  healthCheck = {
                    enable = true;
                    # FS-470: "an enabled probe likewise
                    # requires services.healthCheck.interval". This contract
                    # enabled the probe without one, so the renderer rejected the
                    # whole overlay and the cobalt HAT stopped building:
                    #   provider contract rejected: SMS-041: health check requires
                    #   services.healthCheck.interval when enabled
                    # 30s is the value the renderer's own contract tests use.
                    interval = "30s";
                  };
                };
              };
              # FS-460: this overlay carries a full
              # providerContract, so the inventory MUST realize its terminator and
              # its carriage interface. `runtimeNodes = { }` published provider
              # material with no runtime interface, and the CPM refused the whole
              # site:
              #
              #   FS-460: overlay 'onyx' carries provider
              #   material at cpm.data...overlays.onyx but not at
              #   inventory.controlPlane.sites...overlays.onyx
              #
              # The interface is the contract's own `interfaces.vpn`, on the node
              # the intent names as `terminateOn`.
              runtimeNodes = {
                core-vpn-onyx = {
                  service = {
                    name = "onyx-runtime";
                    interface = "overlay-onyx";
                  };
                };
              };

            };

            opal = {
              provider = "wireguard";
              providerBootstrapDns = {
                # Bootstrap resolver for the WireGuard endpoint hostname before
                # the tunnel is up. Reference the site's own underlay resolver
                # ("self" = the access-iot-srv tenant gateway) rather than the
                # tunnel DNS, which is only reachable through the tunnel itself.
                forwarders = [
                  dnsRuntime.requesters.access-iot-srv.ipv4
                  dnsRuntime.requesters.access-iot-srv.ipv6
                ];
              };
              providerContract = {
                id = "opal";
                provider = {
                  class = "commercial-imported";
                  mode = "egress-only";
                  prefixAuthority = "host-only-128";
                };
                interfaces = {
                  wan = "iot-srv";
                  lan = "up-sel";
                  vpn = "overlay-opal";
                };
                profile = {
                  mode = "generated-peer";
                  generatedPeer = {
                    privateKeyFile = "/run/secrets/opal-private-key";
                    addressesFile = "/run/secrets/opal-address";
                    dnsFile = "/run/secrets/opal-dns";
                    mtu = 1320;
                    peers = [
                      {
                        publicKeyFile = "/run/secrets/opal-public-key";
                        endpointFile = "/run/secrets/opal-endpoint";
                        presharedKeyFile = "/run/secrets/opal-preshared-key";
                        allowedIPs = [
                          "0.0.0.0/0"
                          "::/0"
                        ];
                        persistentKeepalive = 15;
                      }
                    ];
                  };
                };
                runtime = {
                  uuidFile = "/run/network-renderer-wireguard/opal.uuid";
                  generatedConfigPath = "/run/network-renderer-wireguard/opal.conf";
                };
                lan = {
                  ipv4.address = "10.1.1.13/32";
                  ipv6.address = "fd42:dead:beef:2900::d/128";
                };
                wan = {
                  ipv4.method = "auto";
                  ipv6.method = "auto";
                };
                dns.mode = "default";
                firewall.mode = null;
                nat = {
                  ipv4 = {
                    enable = true;
                    sourceCidrs = [ "10.2.31.0/24" ];
                  };
                  ipv6 = {
                    enable = true;
                    sourceCidrs = [ "fd42:dead:beef:231::/64" ];
                  };
                };
                publicIngress = [ ];
                portForwards = [ ];
                services = {
                  dhcp4.enable = false;
                  ra.enable = false;
                  healthCheck = {
                    enable = true;
                    # FS-470: "an enabled probe likewise
                    # requires services.healthCheck.interval". This contract
                    # enabled the probe without one, so the renderer rejected the
                    # whole overlay and the cobalt HAT stopped building:
                    #   provider contract rejected: SMS-041: health check requires
                    #   services.healthCheck.interval when enabled
                    # 30s is the value the renderer's own contract tests use.
                    interval = "30s";
                  };
                };
              };
              # FS-460: same requirement as `onyx` above.
              # The overlay carries a providerContract, so the inventory must
              # realize its terminator and carriage interface; an empty
              # `runtimeNodes` is the empty projection the CPM rejects.
              runtimeNodes = {
                core-vpn-opal = {
                  service = {
                    name = "opal-runtime";
                    interface = "overlay-opal";
                  };
                };
              };
            };

            garnet = {
              provider = "nebula";
              nebula = {
                role = "core-client";
                lighthouse = {
                  node = "core-vpn-garnet-neon";
                  # The lighthouse's own overlay (mesh) address, so this
                  # client site builds its static-host-map without needing the
                  # lighthouse node locally (FS-460).
                  addr4 = "10.80.0.1/24";
                  addr6 = "fd42:dead:beef:80::1/64";
                  endpoint = "198.51.100.102";
                  endpointSourceFile = "/run/secrets/garnet-lighthouse-endpoint4";
                  port = 4243;
                };
              };
              nodes = {
                core-vpn-garnet-cobalt = {
                  addr4 = "10.80.0.2/24";
                  addr6 = "fd42:dead:beef:80::2/64";
                  # Target-only facts (FS-460): the
                  # container/interface this overlay node runs in, and its
                  # nebula group membership.
                  service = {
                    name = "core-vpn-garnet-cobalt";
                    interface = "nebula-garnet";
                    # Underlay is the WAN (pppoe, 1492); a conservative
                    # nebula tun MTU that survives the tunnel (SMS-041: explicit).
                    mtu = 1280;
                    # Bare IPv4 the daemon listens on (target/underlay fact,
                    # SMS-110: explicit; here the WAN-facing core interface).
                    listenHost = "0.0.0.0";
                  };
                  groups = [ "garnet" ];
                };
              };
            };
          };
        };
      };
    };
  };

  # Test-only SAT fixture facts. The network compiler/model ignores this
  # block; prod-network/testing/cobalt-sat-fixture.nix consumes it to build the
  # emulated Wi-Fi AP/client path and the fake ISP world around the REAL
  # rendered cobalt router. Keeping these facts here (rather than in the
  # fixture) means the SAT inventory names the same tenant subnets, bridges,
  # and provider endpoints the model renders.
  testFixtures = {
    cobaltSat = {
      wifi = {
        trunkBridge = "br-lan-trunk";
        clientsBridge = "vlan30";
        planeAnchors = {
          vlan30 = "access-clients:vlan30";
          ap-clients-vpn = "access-clients-vpn:clients-vpn";
          ap-mgmt = "access-mgmt:mgmt";
          ap-unlock = "access-unlock:unlock";
        };
        clientBridge = "vlan30";
        vpnClientBridge = "clients-vpn";
        unlockPlaneBridge = "ap-unlock";
        clientTenant = "cobalt-clients";
        clientVpnTenant = "cobalt-clients-vpn";
        clientGateway4 = "10.2.30.1";
        clientGateway6 = "fd42:dead:beef:230::1";
        clientSubnet4 = "10.2.30.0/24";
        clientSubnet6 = "fd42:dead:beef:230::/64";
        vpnGateway4 = "10.2.31.1";
        vpnGateway6 = "fd42:dead:beef:231::1";
        vpnSubnet4 = "10.2.31.0/24";
        vpnSubnet6 = "fd42:dead:beef:231::/64";
      };
      world = {
        ispBridge = "isp0";
        publicAddress4 = "203.0.113.80";
        publicAddress6 = "2001:db8:c0ba::80";
        publicSubnet4 = "203.0.113.0/24";
        publicSubnet6 = "2001:db8:c0ba::/64";
        resolver = "203.0.113.80";
        httpsName = "ifconfig.me";
        wgEndpoints = {
          onyx = "203.0.113.80:1637";
          opal = "203.0.113.81:1637";
          onyxOverlay4 = "10.1.1.2";
          onyxOverlay6 = "fd42:dead:feed:c1e::2";
          opalOverlay4 = "10.1.1.13";
          opalOverlay6 = "fd42:dead:feed:c1f::2";
          opalAddress4 = "203.0.113.81";
          opalAddress6 = "2001:db8:c0ba::81";
        };
      };
    };
  };
}
