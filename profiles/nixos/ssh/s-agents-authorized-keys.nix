{ lib
, relativeRepo
, ...
}:
let
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  # Explicit break-glass grant for non-protected hosts. Keep this out of
  # deadbeef-authorized-keys.nix, which is imported by protected prod shapes.
  users.users.deadbeef.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysFor "s-agents";
  users.users.root.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysFor "s-agents";
  services.openssh.settings.PermitRootLogin = "prohibit-password";
}
