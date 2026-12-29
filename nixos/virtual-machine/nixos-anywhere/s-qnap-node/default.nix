# QNAP NAS LXD compute node.
#
# Built as an ordinary NixOS LXC image from the repo; the running container
# consumes system update bundles from the mounted qnap-node share. No k3s
# wiring yet; that is layered on later.
{ lib
, relativeRepo
, profiles
, ...
}:
let
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") {
    inherit lib relativeRepo;
  };
in
{
  imports = [ profiles.nixos.containers.lxd-node ];

  networking.hostName = "s-qnap-node";
  nixpkgs.hostPlatform = "aarch64-linux";
  local.lxdNode.enable = true;

  users.users.root.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "s-agents" "l-esp" "l-portal" ];

  system.stateVersion = "26.11";
}
