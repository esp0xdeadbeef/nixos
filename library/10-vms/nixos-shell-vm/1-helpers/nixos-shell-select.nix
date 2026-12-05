{ inputs, ... }:
# The single place that decides which nixos-shell module this guest loads.
#
# nixos-shell 2.3.0 (upstream 59c2a95) replaced 9p with virtiofs and sets
# `virtualisation.sharedDirectories.{writable,cache}`, which only exist on
# nixpkgs 26.11+. The 26.05 option of the same name is the older 9p shape
# (source/target/securityModel), so 2.3.0 cannot evaluate against 26.05.
#
# The reverse is also true and is why there is no longer a per-release branch:
# 2.2.0 *defines* `boot.initrd.systemd.enable` (nixos-shell-config.nix:107-109),
# and 26.11 removed that option, so loading 2.2.0 into a 26.11 tree is a hard
# evaluation error -- not a degraded mode. Selecting per release therefore only
# ever produced one working answer once every guest moved to 26.11, while the
# dead 9p branch kept a module around that could not evaluate at all.
#
# Every guest in this repo builds from the flake's 26.11 `nixpkgs`, so the 9p
# input is retired and the choice is no longer a choice. A guest pointed at an
# older tree again would need 2.2.0 reintroduced here deliberately, together
# with its own release check.
#
# Guests that import this module also inherit the `nixos-shell` option tree, so
# it is safe to import anywhere the module was previously imported directly.
{
  imports = [
    inputs.nixos-shell-virtiofs.nixosModules.nixos-shell
  ];
}
