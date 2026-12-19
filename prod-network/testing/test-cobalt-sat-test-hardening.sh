#!/usr/bin/env bash
# GAMP-ID: SMT-NIXOS-COBALT-SAT-HARDENING-001
# GAMP-SCOPE: software-module-test
#
# Focused regression for the cobalt-new emulated SAT readiness/hardening fix.
# The SAT must wait for the rendered resolver chain and the tenant DHCP DNS
# configuration before asserting resolution, fail loudly with diagnostics on
# timeout/nonzero/missing tokens, and keep negative controls for wired and
# Wi-Fi paths.  Without these waits a slow DHCP/unbound convergence made the
# SAT emit "wired dns4 rc=21" with no diagnostic and no proof of DNS state.
set -euo pipefail

repo="${NIXOS_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
test_file="${repo}/prod-network/testing/cobalt-sat-test.nix"

fail() {
  echo "FAIL cobalt-sat-test-hardening: $*" >&2
  exit 1
}

[[ -f "$test_file" ]] || fail "missing $test_file"

require_literal() {
  local needle="$1"
  grep -Fq -- "$needle" "$test_file" || fail "missing required SAT guard: $needle"
}

# Rendered resolver chain readiness, including both modeled VPN cores.
require_literal 'for ct in ["access-clients", "access-clients-vpn", "downstream-selector", "policy", "upstream-selector", "core", "core-vpn-onyx", "core-vpn-opal"]:'
require_literal 'wait_for(ct + " unbound", "nixos-container run " + ct + " -- systemctl is-active unbound", 180)'
require_literal 'wait_for("tenant wired dhcp dns", "nixos-container run tenant-client -- sh -c '\''resolvectl dns 2>/dev/null | grep -q " + CLIENTS_GW4 + "'\''", 120)'
require_literal 'wait_for("tenant vpn dhcp dns", "nixos-container run tenant-client-vpn -- sh -c '\''resolvectl dns 2>/dev/null | grep -q " + VPN_GW4 + "'\''", 120)'
require_literal 'wait_for("tenant wired default route"'
require_literal 'wait_for("tenant vpn default route"'
require_literal 'wait_for("tenant vpn ipv6 default route"'
require_literal 'ip -4 route show default | grep -q'
require_literal 'ip -6 route show default | grep -q'
require_literal 'wait_for("vpn internet4 ready"'
require_literal 'wait_for("vpn internet6 ready"'
require_literal 'wait_for("wired internet ready"'
require_literal 'wait_for("wired dns ready"'
require_literal 'wait_for("wifi clients internet ready"'
require_literal 'wait_for("wifi clients dns ready"'
require_literal 'wait_for("wifi vpn internet4 ready"'
require_literal 'wait_for("wifi vpn internet6 ready"'
require_literal 'wait_for("wifi vpn dns4 ready"'
require_literal 'wait_for("wifi vpn dns6 ready"'

# Failure diagnostics must run before any positive assertion raises.
require_literal 'def fail_diag(label):'
require_literal 'fail_diag(label)'
require_literal 'raise RuntimeError("SAT FAIL wait timeout: " + label)'
require_literal 'diag tenant-client-vpn'
require_literal 'raise RuntimeError("SAT FAIL timeout " + label)'
require_literal 'raise RuntimeError("SAT FAIL nonzero rc " + str(rc) + " " + label)'

# Negative controls for both wired and Wi-Fi paths must remain.
for control in \
  'wired dns nxdomain' \
  'wired denied destination' \
  'vpn dns nxdomain' \
  'wifi dns nxdomain' \
  'wifi denied destination' \
  'wifi vpn dns nxdomain'; do
  require_literal "$control"
done

# DHCP lease checks must verify both gateway and DNS from the rendered server.
require_literal 'lease_parts[2] != CLIENTS_GW4 or lease_parts[3] != CLIENTS_GW4'
require_literal 'lease_parts[2] != VPN_GW4 or lease_parts[3] != VPN_GW4'

echo "PASS cobalt-sat-test-hardening: resolver-chain/DHCP-DNS readiness waits, failure diagnostics, strict lease checks, and wired+Wi-Fi negative controls present"
