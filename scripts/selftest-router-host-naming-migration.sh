#!/usr/bin/env bash
# Real-range self-test for scripts/check-router-host-naming-migration.sh.
#
# Builds throwaway git repos in a temp dir (never the real repo) and asserts
# the guard fails on every protected shape and passes on docs/scripts changes.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
guard="$repo_root/scripts/check-router-host-naming-migration.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

passed=0
failed=0

new_repo() {
  local d="$tmp/repo-$1"
  git init -q "$d"
  git -C "$d" config user.email t@example.invalid
  git -C "$d" config user.name t
  mkdir -p "$d/docs" "$d/scripts"
  printf 'base\n' >"$d/docs/base.md"
  printf '%s\n' '{"root":"root","nodes":{"root":{"inputs":{"nixpkgs-prod":"nixpkgs-prod"}},"nixpkgs-prod":{"locked":{"rev":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}}' >"$d/flake.lock"
  printf '{ inputs = { nixpkgs-prod = { url = "x"; }; }; }\n' >"$d/flake.nix"
  git -C "$d" add -A
  git -C "$d" commit -qm base
  git -C "$d" branch -f base
  echo "$d"
}

# Run the guard against a throwaway repo by copying it into place.
run_guard() {
  local repo=$1 out rc
  cp "$guard" "$repo/scripts/check-router-host-naming-migration.sh"
  set +e
  out=$(cd "$repo" && bash scripts/check-router-host-naming-migration.sh "base..HEAD" 2>&1)
  rc=$?
  set -e
  printf '%s\n%s\n' "$rc" "$out"
}

expect_fail() {
  local name=$1 repo=$2 res rc
  res=$(run_guard "$repo")
  rc=$(printf '%s' "$res" | head -1)
  if [ "$rc" = "0" ]; then
    echo "FAIL: $name: guard passed but must fail" >&2
    printf '%s\n' "$res" | tail -n +2 >&2
    failed=$((failed + 1))
  elif printf '%s' "$res" | grep -q 'PASS'; then
    echo "FAIL: $name: guard output had PASS with rc=$rc" >&2
    failed=$((failed + 1))
  else
    passed=$((passed + 1))
  fi
}

expect_pass() {
  local name=$1 repo=$2 res rc
  res=$(run_guard "$repo")
  rc=$(printf '%s' "$res" | head -1)
  if [ "$rc" != "0" ] || ! printf '%s' "$res" | grep -q 'PASS'; then
    echo "FAIL: $name: guard must pass" >&2
    printf '%s\n' "$res" | tail -n +2 >&2
    failed=$((failed + 1))
  else
    passed=$((passed + 1))
  fi
}

mk_payload() {
  local repo=$1 path=$2
  mkdir -p "$repo/$(dirname "$path")"
  printf 'changed\n' >"$repo/$path"
  git -C "$repo" add -A
  git -C "$repo" commit -qm "touch $path"
}

# --- protected shapes must fail -------------------------------------------
for shape in \
  "prod-network/prod/intent-neon.nix" \
  "prod-network/prod/inventory-neon.nix" \
  "prod-network/current/inventory-neon.nix" \
  "prod-network/prod/sub/deep/file.nix" \
  "nixos/server/s-router-prod/default.nix" \
  "nixos/server/s-router-prod-extra/default.nix" \
  "nixos/virtual-machine/nixos-shell-vm/s-router-prod/default.nix" \
  "nixos/virtual-machine/nixos-shell-vm/s-router-legacy-prod/default.nix" \
  "nixos/virtual-machine/nixos-shell-vm/s-router-neon-prod/default.nix" \
  "secrets/s-router-prod.yaml" \
  "secrets/s-router-legacy-prod.yaml" \
  "secrets/s-router-neon-prod-vm-macs.yaml" \
  "ssh-keys/deadbeef/s-router-prod/authorized_keys" \
  "ssh-keys/deadbeef/s-router-neon-prod/authorized_keys" \
  "prod-network/testing/intent-neon.nix" \
  "nixos/server/s-router-neon-prod/default.nix" \
; do
  r=$(new_repo "$(printf '%s' "$shape" | tr '/.' '__')")
  mk_payload "$r" "$shape"
  expect_fail "$shape" "$r"
done

# --- prod pin change in flake.lock must fail ------------------------------
r=$(new_repo lock-prod-rev)
printf '%s\n' '{"root":"root","nodes":{"root":{"inputs":{"nixpkgs-prod":"nixpkgs-prod"}},"nixpkgs-prod":{"locked":{"rev":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}}}' >"$r/flake.lock"
git -C "$r" add -A; git -C "$r" commit -qm "move prod pin"
expect_fail "flake.lock prod rev" "$r"

# --- non-prod flake.lock change must pass ---------------------------------
r=$(new_repo lock-other)
printf '%s\n' '{"root":"root","nodes":{"root":{"inputs":{"nixpkgs-prod":"nixpkgs-prod","other":"other"}},"nixpkgs-prod":{"locked":{"rev":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},"other":{"locked":{"rev":"cccccccccccccccccccccccccccccccccccccccc"}}}}' >"$r/flake.lock"
git -C "$r" add -A; git -C "$r" commit -qm "move non-prod pin"
expect_pass "flake.lock non-prod rev" "$r"

# --- prod input added in flake.nix must fail ------------------------------
r=$(new_repo flake-nix-prod)
printf '{ inputs = { nixpkgs-prod = { url = "y"; }; }; }\n' >"$r/flake.nix"
git -C "$r" add -A; git -C "$r" commit -qm "prod input change"
expect_fail "flake.nix prod input" "$r"

# --- docs/scripts changes must pass ---------------------------------------
r=$(new_repo docs)
mk_payload "$r" "docs/router-host-naming-migration.md"
expect_pass "docs/scripts change" "$r"

r=$(new_repo script)
mk_payload "$r" "scripts/check-router-host-naming-migration.sh"
expect_pass "scripts change" "$r"

r=$(new_repo prod-readme)
mk_payload "$r" "prod-network/README.md"
expect_pass "prod-network README" "$r"

echo "guard range selftest: PASS=$passed FAIL=$failed"
[ "$failed" -eq 0 ]
