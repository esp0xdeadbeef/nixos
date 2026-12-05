# Track the nixos-26.11 release channel: l-esp is a daily-driver workstation
# whose role does not depend on a specific release series, so it follows the
# newest release branch rather than the flake's older 26.05 pin. s-tau (the
# builder) made the move first and l-envil followed; l-esp is the last of the
# three, and the three are kept on the same tree so build offloads never cross
# release series.
#
# The value names a flake input (any input exposing `lib` and `legacyPackages`);
# `stable` means the flake's release-pinned `nixpkgs` and is the default.
{ nixpkgs = "nixpkgs-26-11"; }
