#!/usr/bin/env bash
# Check an FRR store path's installed scripts for non-store or build-platform
# shebangs. Cross builds must invoke the target (aarch64) store bash, never
# /bin/bash, /bin/sh or an x86_64 bash.
#
# Usage: scripts/check-frr-cross-shebangs.sh /nix/store/...-frr...
set -euo pipefail

[ "$#" -eq 1 ] || {
  echo "usage: $0 <frr-store-path>" >&2
  exit 2
}
frr="$1"
[ -d "$frr" ] || {
  echo "error: not a directory: $frr" >&2
  exit 1
}
expected_arch="${EXPECTED_ARCH:-aarch64}"

bad=0
checked=0

while IFS= read -r -d '' file; do
  magic=
  IFS= read -r -n 2 magic < "$file" 2>/dev/null || true
  [ "$magic" = '#!' ] || continue

  line=
  IFS= read -r line < "$file" || true
  interp=${line#\#!}
  interp=${interp%% *}
  checked=$((checked + 1))

  case "$interp" in
    /nix/store/*)
      case "$interp" in
        */bin/bash | */bin/sh)
          case "$interp" in
            *"$expected_arch"*) ;;
            *)
              echo "error: non-$expected_arch shell shebang in $file: $line" >&2
              bad=1
              ;;
          esac
          ;;
      esac
      ;;
    *)
      echo "error: shebang interpreter outside /nix/store in $file: $line" >&2
      bad=1
      ;;
  esac

  printf '%s: %s\n' "${file#"$frr"/}" "$line"
done < <(find "$frr/bin" "$frr/libexec" -type f -print0 2>/dev/null)

if [ "$checked" -eq 0 ]; then
  echo "error: no shebang scripts found under $frr/bin or $frr/libexec" >&2
  exit 1
fi

exit "$bad"
