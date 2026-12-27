{ lib
, relativeRepo
, ...
}:
let
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  # WARNING: this profile is imported by protected prod router VMs through
  # nixos-shell-host.common. Do not add s-agents or experimental keys here;
  # use profiles.nixos.ssh.s-agents-authorized-keys on non-protected hosts.
  users.users.deadbeef.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "l-portal" "l-esp" "s-sigma" "s-sigma-root" ];
}
