{ lib
, relativeRepo
, ...
}:
let
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  users.users.deadbeef.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "l-portal" "l-esp" "s-sigma" "s-sigma-root" "s-agents" ];
}
