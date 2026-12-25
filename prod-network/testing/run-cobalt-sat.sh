#!/usr/bin/env bash
# Deterministic repeatable emulated cobalt-new SAT runner.
#
# The SAT is a NixOS VM test that renders the real cobalt-new host/containers
# from prod-network/testing intent+inventory, attaches only a fake ISP/world
# fixture, materializes ephemeral fake secrets inside the VM, and proves DNS,
# HTTPS 200, traceroute, IPv4 and modeled IPv6 egress from wired and emulated
# Wi-Fi clients (including negative controls).
#
# This wrapper stages a temporary copy of the nixos checkout whose network-*
# flake inputs point at the local owning checkouts (so the test exercises the
# current main checkouts, not stale GitHub pins), builds the nixosTest, and
# writes a deterministic PASS/FAIL report. On failure it also creates a
# router-bot feedback item and job verdict so agents see the failure.
set -euo pipefail

NIXOS_REPO="${NIXOS_REPO:-/home/deadbeef/github/nixos}"
SITE_REPO="${SITE_REPO:-/home/deadbeef/github/network-site-esp}"
NETWORK_REPO_DIR="${NETWORK_REPO_DIR:-/home/deadbeef/github}"
ROUTER_ROOT="${ROUTER_ROOT:-/persist/home/deadbeef/router-bot}"
TIMEOUT_SECONDS="${COBALT_SAT_BUILD_TIMEOUT:-1800}"
SOURCE_MODE="${COBALT_SAT_SOURCE:-head}" # head | worktree
FEEDBACK_FILE="${COBALT_SAT_FEEDBACK_FILE:-$ROUTER_ROOT/state/feedback.md}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
JOB_ID="cobalt-sat-$STAMP"
REPORT_DIR="${COBALT_SAT_REPORT_DIR:-$ROUTER_ROOT/state/jobs/$JOB_ID}"
mkdir -p "$REPORT_DIR"
REPORT="$REPORT_DIR/report.md"
LOG="$REPORT_DIR/nix-build.log"
STATUS="failed-goal"

write_report_header() {
  local verdict="$1"
  {
    printf '# Cobalt-new emulated SAT %s\n\n' "$JOB_ID"
    printf 'Verdict: %s\n' "$verdict"
    printf 'Timestamp: %s\n' "$STAMP"
    printf 'NixOS checkout: %s (%s)\n' "$NIXOS_REPO" "$SOURCE_MODE"
    printf 'Site fixture checkout: %s (staged egress-chain copy)\n' "$SITE_REPO"
    printf 'Report dir: %s\n' "$REPORT_DIR"
    printf 'Build log: %s\n\n' "$LOG"
    printf '## Checkouts\n\n'
    for repo in nixos network-renderer-nixos network-renderer-wireguard network-control-plane-model network-realization-model network-site-esp; do
      local dir="$NETWORK_REPO_DIR/$repo"
      [[ "$repo" == "nixos" ]] && dir="$NIXOS_REPO"
      if [[ -d "$dir/.git" ]]; then
        printf -- '- %s: %s\n' "$repo" "$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo unknown)"
      fi
    done
    printf '\n## Command\n\n```sh\n%s\n```\n\n' "COBALT_SAT_RUN_ID=$STAMP NIXOS_SRC=<staged> SITE_REPO=$SITE_REPO nix build --impure --no-link --no-write-lock-file -L --expr 'import <staged>/prod-network/testing/cobalt-sat-test.nix'"
  } >"$REPORT"
}

fail_and_feedback() {
  local reason="$1"
  {
    printf 'FAIL: %s\n\n' "$reason"
    if [[ -s "$LOG" ]]; then
      printf '## Build log tail\n\n```text\n'
      tail -n 160 "$LOG"
      printf '\n```\n'
    fi
  } >>"$REPORT"
  printf '%s\n' "$STATUS" >"$REPORT_DIR/status"
  if [[ -n "$FEEDBACK_FILE" ]]; then
    mkdir -p "$(dirname "$FEEDBACK_FILE")"
    printf -- '- [ ] %s: cobalt-new emulated SAT FAILed: %s; report %s\n' "$STAMP" "$reason" "$REPORT" >>"$FEEDBACK_FILE"
  fi
  echo "FAIL cobalt-new SAT: $reason; report $REPORT" >&2
  exit 1
}

# Serialize runs. A second concurrent invocation reports busy rather than
# interleaving VM builds/report files.
LOCK="${COBALT_SAT_LOCK:-$ROUTER_ROOT/state/cobalt-sat.lock}"
mkdir -p "$(dirname "$LOCK")"
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "cobalt-new SAT already running; skipping" >&2
  exit 0
fi

write_report_header "RUNNING"

work="$(mktemp -d "${TMPDIR:-/tmp}/cobalt-sat-src.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if [[ "$SOURCE_MODE" == "worktree" ]]; then
  tar -C "$NIXOS_REPO" --exclude=.git -cf - . | tar -C "$work" -xf -
else
  git -C "$NIXOS_REPO" archive HEAD | tar -C "$work" -xf -
fi

# Stage the site egress-chain fixture from the requested SITE_REPO checkout
# with its model intent symlinks pointed at the STAGED NixOS source, not at a
# machine-local checkout.  The fixture's committed model links are generated
# at run time by prepare.sh; copying only the small egress-chain tree keeps the
# test deterministic even if the working tree or checkout location differs
# from the committed HEAD being tested.
site_fixture="$work/site-fixture"
mkdir -p "$site_fixture/GAMP/HAT"
cp -a "$SITE_REPO/GAMP/HAT/egress-chain" "$site_fixture/GAMP/HAT/"
mkdir -p "$site_fixture/GAMP/HAT/dnsperf"
cp -a "$SITE_REPO/GAMP/HAT/dnsperf/hatdns" "$site_fixture/GAMP/HAT/dnsperf/"
ln -sfn "$work/prod-network/testing/intent-cobalt.nix" "$site_fixture/GAMP/HAT/egress-chain/model/intent-cobalt.nix"
ln -sfn "$work/prod-network/testing/intent-neon.nix" "$site_fixture/GAMP/HAT/egress-chain/model/intent-neon.nix"

if ! bash "$work/scripts/check-sops-recipients.sh" \
  >"$REPORT_DIR/sops-recipients.log" 2>&1; then
  write_report_header "FAIL"
  fail_and_feedback "trial sops recipients check failed (see $REPORT_DIR/sops-recipients.log)"
fi

# Point the three owned renderer/model flake inputs at local main checkouts.
python3 - "$work/flake.nix" "$NETWORK_REPO_DIR" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
root = pathlib.Path(sys.argv[2])
text = path.read_text()
for repo in ("network-renderer-nixos", "network-renderer-wireguard", "network-control-plane-model"):
    old = f'url = "github:esp0xdeadbeef/{repo}";'
    new = f'url = "path:{root / repo}";'
    if old not in text:
        raise SystemExit(f"missing flake input url for {repo}")
    text = text.replace(old, new)
path.write_text(text)
PY

cd "$work"
if ! timeout 120 nix flake lock \
  --offline --extra-experimental-features 'nix-command flakes' \
  --update-input network-renderer-nixos \
  --update-input network-renderer-wireguard \
  --update-input network-control-plane-model \
  >"$REPORT_DIR/stage-lock.log" 2>&1; then
  write_report_header "FAIL"
  fail_and_feedback "staging flake lock update failed (see $REPORT_DIR/stage-lock.log)"
fi

set +e
# A fresh run id changes the test-driver derivation so `nix build` executes the
# VM test even when an earlier run already built an otherwise identical store
# path (a cache hit produces no VM log and would look like a false failure).
COBALT_SAT_RUN_ID="$STAMP" NIXOS_SRC="$work" SITE_REPO="$site_fixture" \
  timeout "$TIMEOUT_SECONDS" nix build --impure --no-link --no-write-lock-file -L \
  --expr "import $work/prod-network/testing/cobalt-sat-test.nix" \
  >"$LOG" 2>&1
rc=$?
set -e

if [[ "$rc" -eq 124 ]]; then
  write_report_header "FAIL"
  fail_and_feedback "SAT build timed out after ${TIMEOUT_SECONDS}s"
fi
if [[ "$rc" -ne 0 ]]; then
  write_report_header "FAIL"
  fail_and_feedback "SAT nixosTest build failed with exit code $rc"
fi
if ! grep -Fq "SAT RUN_ID $STAMP" "$LOG"; then
  write_report_header "FAIL"
  fail_and_feedback "SAT build succeeded but emitted no SAT RUN_ID $STAMP marker (cached/stale result; the VM test did not execute this run)"
fi
if ! grep -Fq 'SAT PASS:' "$LOG"; then
  write_report_header "FAIL"
  fail_and_feedback "SAT build succeeded but emitted no SAT PASS verdict line"
fi
if grep -q 'SAT FAIL' "$LOG"; then
  write_report_header "FAIL"
  fail_and_feedback "SAT log contains a SAT FAIL assertion"
fi

write_report_header "PASS"
{
  printf '\n## Result\n\nPASS\n\n'
  printf 'The nixosTest passed all positive assertions and negative controls.\n\n'
  printf 'Proved:\n'
  printf -- '- wired tenant: DNS resolution, HTTPS 200 through 203.0.113.80, multi-hop traceroute IPv4\n'
  printf -- '- wired modeled VPN tenant: IPv4 and IPv6 DNS, ping, HTTPS 200, multi-hop traceroute through rendered onyx/opal WireGuard + NAT44/NAT66\n'
  printf -- '- emulated Wi-Fi client on the clients SSID: SAE association, DHCP from the rendered access-clients gateway, DNS, HTTPS 200, multi-hop traceroute, NXDOMAIN and denied-destination negative controls\n'
  printf -- '- emulated Wi-Fi client on the clients-vpn SSID: SAE association, DHCPv4, RA IPv6, IPv4/IPv6 DNS, ping, HTTPS 200, multi-hop traceroute, NXDOMAIN negative control\n\n'
  printf '## SAT verdict lines\n\n```text\n'
  grep -E 'vm-test-run-cobalt-sat> (PASS|SAT PASS|WIFI_LEASE|WIFI_VPN_LEASE)' "$LOG" | tail -n 120
  printf '\n```\n'
} >>"$REPORT"
printf 'success\n' >"$REPORT_DIR/status"
jq -n --arg job_id "$JOB_ID" --arg report "$REPORT" --arg status "success" \
  '{job_id:$job_id,kind:"cobalt-sat",status:$status,report:$report}' >"$REPORT_DIR/meta.json"
printf 'PASS cobalt-new SAT; report %s\n' "$REPORT"
