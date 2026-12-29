# Per-environment Nebula cluster overlay registry.
#
# Each trust zone has its own CA, host certificates, subnet, lighthouse
# address/port and secret names. The parameterized overlay profile consumes
# these entries; hosts only choose which environments they join and where that
# host's encrypted certificate document lives. `nebula.mesh` (100.64.0.0/24)
# is a separate overlay for fleet management/build/Git-mirror traffic and is
# not part of this registry.
{
  prod = {
    name = "prod";
    subnet = "100.67.0.0/24";
    lighthouseAddress = "100.67.0.20";
    lighthousePort = 4246;
    ingressAddress = "100.67.0.23";
    tunDevice = "nebula.prod";
    secretPrefix = "nebula-prod";
  };

  preprod = {
    name = "preprod";
    subnet = "100.66.0.0/24";
    lighthouseAddress = "100.66.0.20";
    lighthousePort = 4242;
    ingressAddress = "100.66.0.21";
    tunDevice = "nebula.preprod";
    secretPrefix = "nebula-preprod";
  };

  testing = {
    name = "testing";
    subnet = "100.68.0.0/24";
    lighthouseAddress = "100.68.0.20";
    lighthousePort = 4247;
    ingressAddress = "100.68.0.21";
    tunDevice = "nebula.testing";
    secretPrefix = "nebula-testing";
  };
}
