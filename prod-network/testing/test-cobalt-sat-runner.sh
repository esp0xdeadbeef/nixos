#!/usr/bin/env bash
#
# Focused regressions for the deterministic cobalt-new HAT runner:
#   * every invocation must supply a fresh run id that changes the nixosTest
#     derivation, otherwise a store-cache hit produces no VM log and the runner
#     either falsely fails or accepts a stale result;
#   * a log without this run's HAT RUN_ID marker must fail and emit a clear
#     report/status instead of passing;
#   * build failure/timeouts must fail loudly with report/status and must not
#     append failure entries to operator feedback.md.
set -euo pipefail

repo="${NIXOS_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Behavioral tests use a fake nix so no VM is built; the real test derivation
# still comes from cobalt-sat-test.nix (VM-emulated HAT) and is passed the runner's env.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/nix" <<'SH'
#!/bin/sh
if [ "${1:-}" = "flake" ]; then
  exit 0
fi
if [ "${1:-}" = "build" ]; then
  printf '%s' "${COBALT_SAT_RUN_ID:-}" >"${CAPTURE_FILE:?}"
  mode="${FAKE_NIX_MODE:-pass}"
  if [ "$mode" = "timeout" ]; then
    exit 124
  fi
  if [ "$mode" = "fail" ]; then
    echo "error: mocked build failure" >&2
    exit 1
  fi
  if [ "$mode" = "pass" ] && [ -n "${COBALT_SAT_RUN_ID:-}" ]; then
    echo "vm-test-run-cobalt-hat> HAT RUN_ID ${COBALT_SAT_RUN_ID}"
  fi
  echo "vm-test-run-cobalt-hat> HAT PASS: mocked"
  exit 0
fi
exit 0
SH
chmod +x "$tmp/bin/nix"

# Source contract: test script must carry the run id into its log.
grep -Fq 'COBALT_SAT_RUN_ID' "${repo}/prod-network/testing/cobalt-sat-test.nix" \
  || { echo "FAIL cobalt-sat-runner: test script does not read COBALT_SAT_RUN_ID" >&2; exit 1; }
grep -Fq 'HAT RUN_ID' "${repo}/prod-network/testing/cobalt-sat-test.nix" \
  || { echo "FAIL cobalt-sat-runner: test script does not emit HAT RUN_ID marker" >&2; exit 1; }
# The runner must stage the site egress-chain fixture and point its model intent
# symlinks at the STAGED nixos source, not at a machine-local checkout.
grep -Fq 'site_fixture="$work/site-fixture"' "${repo}/prod-network/testing/run-cobalt-sat.sh" \
  || { echo "FAIL cobalt-sat-runner: runner does not stage site egress-chain fixture" >&2; exit 1; }
grep -Fq 'cp -a "$SITE_REPO/GAMP/HAT/dnsperf/hatdns" "$site_fixture/GAMP/HAT/dnsperf/"' "${repo}/prod-network/testing/run-cobalt-sat.sh" \
  || { echo "FAIL cobalt-sat-runner: staged site fixture omits dnsperf/hatdns required by tenant-resolver.nix" >&2; exit 1; }
grep -Fq 'ln -sfn "$work/prod-network/testing/intent-cobalt.nix" "$site_fixture/GAMP/HAT/egress-chain/model/intent-cobalt.nix"' "${repo}/prod-network/testing/run-cobalt-sat.sh" \
  || { echo "FAIL cobalt-sat-runner: staged site model intent does not point at staged nixos source" >&2; exit 1; }
grep -Fq 'SITE_REPO="$site_fixture"' "${repo}/prod-network/testing/run-cobalt-sat.sh" \
  || { echo "FAIL cobalt-sat-runner: HAT build does not consume staged site fixture" >&2; exit 1; }

run_case() {
  local mode="$1" tag="$2"
  local case_dir="$tmp/$tag"
  mkdir -p "$case_dir"
  printf '# Operator feedback sentinel\n' >"$case_dir/feedback.md"
  set +e
  PATH="$tmp/bin:$PATH" \
  CAPTURE_FILE="$case_dir/captured-run-id" \
  FAKE_NIX_MODE="$mode" \
  COBALT_SAT_SOURCE=worktree \
  COBALT_SAT_REPORT_DIR="$case_dir/report" \
  COBALT_SAT_FEEDBACK_FILE="$case_dir/feedback.md" \
  COBALT_SAT_LOCK="$case_dir/lock" \
  COBALT_SAT_BUILD_TIMEOUT=30 \
  NIXOS_REPO="$repo" \
  SITE_REPO="${SITE_REPO:-/home/deadbeef/github/network-site-esp}" \
    "${repo}/prod-network/testing/run-cobalt-sat.sh" \
    >"$case_dir/runner.out" 2>"$case_dir/runner.err"
  CASE_RC=$?
  set -e
}

# 1. Success: the runner must pass a non-empty run id to nix build and verify
# the matching marker in the log.
run_case pass ok
if [[ "$CASE_RC" -ne 0 ]]; then
  echo "FAIL cobalt-sat-runner: success case rc=$CASE_RC" >&2
  cat "$tmp/ok/runner.err" >&2
  exit 1
fi
[[ -s "$tmp/ok/captured-run-id" ]] || { echo "FAIL cobalt-sat-runner: runner did not pass COBALT_SAT_RUN_ID to nix build" >&2; exit 1; }
run_id="$(cat "$tmp/ok/captured-run-id")"
grep -Fq "HAT RUN_ID $run_id" "$tmp/ok/report/nix-build.log" \
  || { echo "FAIL cobalt-sat-runner: report log missing run marker" >&2; exit 1; }
grep -Fq 'Verdict: PASS' "$tmp/ok/report/report.md" \
  || { echo "FAIL cobalt-sat-runner: success report not PASS" >&2; exit 1; }
[[ "$(cat "$tmp/ok/feedback.md")" = "# Operator feedback sentinel" ]] || { echo "FAIL cobalt-sat-runner: success modified feedback" >&2; exit 1; }
[[ "$(cat "$tmp/ok/report/status")" = success ]] || { echo "FAIL cobalt-sat-runner: success status not success" >&2; exit 1; }

# 2. Stale/cached result: HAT PASS without this run's marker must fail, write a
# failure report and status=failed-goal, and leave operator feedback untouched.
run_case stale stale
if [[ "$CASE_RC" -eq 0 ]]; then
  echo "FAIL cobalt-sat-runner: stale/cached result accepted as PASS" >&2
  exit 1
fi
grep -Fq 'Verdict: FAIL' "$tmp/stale/report/report.md" \
  || { echo "FAIL cobalt-sat-runner: stale report not FAIL" >&2; exit 1; }
grep -Fq 'HAT RUN_ID' "$tmp/stale/report/report.md" \
  || { echo "FAIL cobalt-sat-runner: stale report does not name missing run marker" >&2; exit 1; }
[[ "$(cat "$tmp/stale/feedback.md")" = "# Operator feedback sentinel" ]] \
  || { echo "FAIL cobalt-sat-runner: stale failure modified feedback.md" >&2; exit 1; }
[[ "$(cat "$tmp/stale/report/status")" = failed-goal ]] \
  || { echo "FAIL cobalt-sat-runner: stale status not failed-goal" >&2; exit 1; }

# 3. Build timeout must fail loudly with report and leave feedback untouched.
run_case timeout timeout
if [[ "$CASE_RC" -eq 0 ]]; then
  echo "FAIL cobalt-sat-runner: timeout accepted as PASS" >&2
  exit 1
fi
grep -Fq 'timed out' "$tmp/timeout/report/report.md" \
  || { echo "FAIL cobalt-sat-runner: timeout report does not say timed out" >&2; exit 1; }
[[ "$(cat "$tmp/timeout/feedback.md")" = "# Operator feedback sentinel" ]] \
  || { echo "FAIL cobalt-sat-runner: timeout failure modified feedback.md" >&2; exit 1; }

echo "PASS cobalt-sat-runner: unique run id forces execution, stale cache fails, failure/timeout report+status clear and feedback untouched (HAT wording)"
