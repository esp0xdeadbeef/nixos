#!/usr/bin/env bash
# Hermetic self-check for the cross-build guard and deploy wrapper.
# Uses a fake nix/nixos-rebuild so it needs no flake evaluation or network.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

command -v jq >/dev/null || { echo "test needs jq" >&2; exit 2; }

cat > "$tmp/nix" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
if [[ "$args" == *"builtins.currentSystem"* ]]; then
  printf '%s\n' "${FAKE_HOST_SYSTEM:-x86_64-linux}"
  exit 0
fi
if [[ "$args" == *"config.nixpkgs.hostPlatform.system"* ]]; then
  printf '%s\n' "${FAKE_HOST_SYSTEM:-aarch64-linux}"
  exit 0
fi
if [[ "$args" == *"config.nixpkgs.buildPlatform.system"* ]]; then
  printf '%s\n' "${FAKE_BUILD_SYSTEM:-x86_64-linux}"
  exit 0
fi
if [[ "$args" == *"config.system.build.toplevel.drvPath"* ]]; then
  printf '/nix/store/%s.drv\n' "${FAKE_DRV_NAME:-test-system}"
  exit 0
fi
if [[ "$args" == *"derivation show"* ]]; then
  systems=${FAKE_SYSTEMS:-x86_64-linux}
  {
    printf '{"derivations":{'
    sep=""
    i=0
    for s in $systems; do
      i=$((i + 1))
      printf '%s"drv%d":{"system":"%s"}' "$sep" "$i" "$s"
      sep=","
    done
    printf '}}\n'
  }
  exit 0
fi
echo "fake nix: unsupported args: $args" >&2
exit 1
FAKE
chmod +x "$tmp/nix"

cat > "$tmp/nixos-rebuild" <<'FAKE'
#!/usr/bin/env bash
printf 'argv=%s\n' "$*" >> "${FAKE_REBUILD_LOG:?}"
printf 'reexec_env=%s\n' "${_NIXOS_REBUILD_REEXEC:-}" >> "$FAKE_REBUILD_LOG"
printf 'wrong_env=%s\n' "${NIXOS_REBUILD_REEXEC_ENV:-}" >> "$FAKE_REBUILD_LOG"
exit "${FAKE_REBUILD_EXIT:-0}"
FAKE
chmod +x "$tmp/nixos-rebuild"

fail=0
expect_fail() {
  local name="$1"; shift
  if "$@" >"$tmp/out" 2>"$tmp/err"; then
    echo "FAIL: $name unexpectedly succeeded" >&2
    fail=1
  else
    echo "ok: $name rejected"
  fi
}

expect_fail "native aarch64 graph on x86_64 builder" \
  env NIX_BIN="$tmp/nix" JQ_BIN=jq CROSS_BUILD_HOST_SYSTEM=x86_64-linux \
    FAKE_HOST_SYSTEM=aarch64-linux FAKE_BUILD_SYSTEM=aarch64-linux \
    "$repo_root/scripts/verify-cross-build.sh" .#s-nodus
grep -q 'cross-x86_64' "$tmp/err" || { echo "FAIL: native rejection lacks cross hint" >&2; fail=1; }

expect_fail "cross graph with an aarch64 derivation" \
  env NIX_BIN="$tmp/nix" JQ_BIN=jq CROSS_BUILD_HOST_SYSTEM=x86_64-linux \
    FAKE_HOST_SYSTEM=aarch64-linux FAKE_BUILD_SYSTEM=x86_64-linux \
    FAKE_SYSTEMS='x86_64-linux aarch64-linux' \
    "$repo_root/scripts/verify-cross-build.sh" .#s-nodus-cross-x86_64
grep -q 'aarch64-linux' "$tmp/err" || { echo "FAIL: foreign drv system not reported" >&2; fail=1; }

out="$(env NIX_BIN="$tmp/nix" JQ_BIN=jq CROSS_BUILD_HOST_SYSTEM=x86_64-linux \
  FAKE_HOST_SYSTEM=aarch64-linux FAKE_BUILD_SYSTEM=x86_64-linux \
  FAKE_SYSTEMS='x86_64-linux x86_64-linux' \
  "$repo_root/scripts/verify-cross-build.sh" .#s-nodus-cross-x86_64 2>"$tmp/err")"
[[ "$out" == /nix/store/*.drv ]] || { echo "FAIL: verify did not print drv path" >&2; fail=1; }
grep -q 'platform=x86_64-linux' "$tmp/err" || { echo "FAIL: verify summary missing" >&2; fail=1; }
echo "ok: verified all-x86_64 cross graph"

# Deploy wrapper: passes --no-reexec, sets the correct env var, runs once.
log="$tmp/rebuild.log"
env NIX_BIN="$tmp/nix" JQ_BIN=jq NIXOS_REBUILD_BIN="$tmp/nixos-rebuild" \
  FAKE_REBUILD_LOG="$log" CROSS_BUILD_HOST_SYSTEM=x86_64-linux \
  FAKE_HOST_SYSTEM=aarch64-linux FAKE_BUILD_SYSTEM=x86_64-linux \
  FAKE_SYSTEMS='x86_64-linux' \
  "$repo_root/scripts/deploy-cross.sh" boot .#s-nodus-cross-x86_64 \
  --target-host deadbeef@example --sudo >"$tmp/out" 2>"$tmp/err"
grep -q -- '--no-reexec' "$log" || { echo "FAIL: deploy did not pass --no-reexec" >&2; fail=1; }
grep -q '^reexec_env=1$' "$log" || { echo "FAIL: deploy did not set _NIXOS_REBUILD_REEXEC=1" >&2; fail=1; }
grep -q '^argv=boot --flake .#s-nodus-cross-x86_64 --no-reexec --target-host deadbeef@example --sudo$' "$log" \
  || { echo "FAIL: unexpected deploy argv: $(cat "$log")" >&2; fail=1; }
echo "ok: deploy wrapper uses --no-reexec and _NIXOS_REBUILD_REEXEC"

# Wrong environment variable is rejected before invoking nixos-rebuild.
log2="$tmp/rebuild2.log"
expect_fail "wrong NIXOS_REBUILD_REEXEC_ENV variable" \
  env NIX_BIN="$tmp/nix" JQ_BIN=jq NIXOS_REBUILD_BIN="$tmp/nixos-rebuild" \
  FAKE_REBUILD_LOG="$log2" NIXOS_REBUILD_REEXEC_ENV=1 \
  CROSS_BUILD_HOST_SYSTEM=x86_64-linux FAKE_HOST_SYSTEM=aarch64-linux \
  FAKE_BUILD_SYSTEM=x86_64-linux FAKE_SYSTEMS='x86_64-linux' \
  "$repo_root/scripts/deploy-cross.sh" boot .#s-nodus-cross-x86_64
[ ! -e "$log2" ] || { echo "FAIL: nixos-rebuild ran despite wrong env var" >&2; fail=1; }
grep -q '_NIXOS_REBUILD_REEXEC' "$tmp/err" || { echo "FAIL: wrong env rejection lacks correct variable" >&2; fail=1; }

# Failed deploy is a single attempt, never an unbounded retry/reboot loop.
log3="$tmp/rebuild3.log"
expect_fail "failed deploy is not retried" \
  env NIX_BIN="$tmp/nix" JQ_BIN=jq NIXOS_REBUILD_BIN="$tmp/nixos-rebuild" \
  FAKE_REBUILD_LOG="$log3" FAKE_REBUILD_EXIT=1 \
  CROSS_BUILD_HOST_SYSTEM=x86_64-linux FAKE_HOST_SYSTEM=aarch64-linux \
  FAKE_BUILD_SYSTEM=x86_64-linux FAKE_SYSTEMS='x86_64-linux' \
  "$repo_root/scripts/deploy-cross.sh" boot .#s-nodus-cross-x86_64
[ "$(wc -l < "$log3")" -eq 3 ] || { echo "FAIL: expected one invocation (3 log lines), got: $(cat "$log3")" >&2; fail=1; }
echo "ok: failed deploy runs exactly once"

# Repo guards: no unbounded deploy loops, no wrong env var used as a fix.
if grep -Eq '^[[:space:]]*while[[:space:]]*:' "$repo_root/dev-updaters/start-all.yaml"; then
  echo "FAIL: dev-updaters/start-all.yaml still has an unbounded while loop" >&2
  fail=1
fi
if grep -RInE 'export[[:space:]]+NIXOS_REBUILD_REEXEC_ENV|NIXOS_REBUILD_REEXEC_ENV=1' \
    "$repo_root/scripts" "$repo_root/dev-updaters" \
    --exclude='test-cross-build-guard.sh' >/dev/null 2>&1; then
  echo "FAIL: wrong re-exec environment variable is used in repo scripts/docs" >&2
  fail=1
fi
echo "ok: no unbounded deploy loops or wrong re-exec env var"

# FRR shebang checker: rejects host /bin shebangs and build-arch bash, accepts
# target store bash.
good_frr="$tmp/frr-good"
mkdir -p "$good_frr/bin" "$good_frr/libexec/frr"
printf '#!%s\necho ok\n' \
  '/nix/store/00000000000000000000000000000000-bash-interactive-aarch64-unknown-linux-gnu-5.3/bin/sh' \
  > "$good_frr/libexec/frr/frrinit.sh"
printf '#!%s\necho ok\n' \
  '/nix/store/00000000000000000000000000000000-bash-interactive-aarch64-unknown-linux-gnu-5.3/bin/bash' \
  > "$good_frr/libexec/frr/frrcommon.sh"
"$repo_root/scripts/check-frr-cross-shebangs.sh" "$good_frr" > "$tmp/frr-good.out"
grep -q 'frrinit.sh:.*aarch64-unknown-linux-gnu.*/bin/sh' "$tmp/frr-good.out" \
  || { echo "FAIL: checker output missing patched frrinit shebang" >&2; fail=1; }
echo "ok: FRR checker accepts target store-bash shebangs"

bad_frr="$tmp/frr-bad"
mkdir -p "$bad_frr/libexec/frr"
printf '#!/bin/bash\necho bad\n' > "$bad_frr/libexec/frr/frrinit.sh"
expect_fail "FRR checker rejects /bin/bash shebang" \
  "$repo_root/scripts/check-frr-cross-shebangs.sh" "$bad_frr"
grep -q 'outside /nix/store' "$tmp/err" || { echo "FAIL: /bin shebang not reported" >&2; fail=1; }

bad_arch="$tmp/frr-bad-arch"
mkdir -p "$bad_arch/libexec/frr"
printf '#!%s\necho bad\n' \
  '/nix/store/00000000000000000000000000000000-bash-interactive-x86_64-unknown-linux-gnu-5.3/bin/bash' \
  > "$bad_arch/libexec/frr/frrinit.sh"
expect_fail "FRR checker rejects build-arch bash shebang" \
  "$repo_root/scripts/check-frr-cross-shebangs.sh" "$bad_arch"
grep -q 'non-aarch64 shell shebang' "$tmp/err" || { echo "FAIL: x86_64 bash not reported" >&2; fail=1; }

exit "$fail"
