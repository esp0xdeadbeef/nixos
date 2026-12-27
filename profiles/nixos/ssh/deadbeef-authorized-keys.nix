{ lib
, relativeRepo
, ...
}:
let
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  # `s-agents` is the declared P0/break-glass box; see docs/p0-breakglass.md.
  users.users.deadbeef.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "l-portal" "l-esp" "s-sigma" "s-sigma-root" "s-agents" ];
}
