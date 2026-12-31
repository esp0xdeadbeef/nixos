# Flake-level checks for this repo.
#
# `checks.<system>.formatting` makes `nix flake check` fail when the tracked
# tree drifts from nixpkgs-fmt; it is the same formatter `nix fmt` and the
# pre-commit hook use, so there is one formatting truth. The derivation lives
# here (not in flake.nix) so the flake stays small per AGENTS.md; the owner
# decision is recorded in docs/formatting-gate.md.
{ pkgs, src }:
{
  formatting = pkgs.runCommand "formatting-check" { nativeBuildInputs = [ pkgs.nixpkgs-fmt ]; } ''
    nixpkgs-fmt --check ${src}
    touch $out
  '';
}
