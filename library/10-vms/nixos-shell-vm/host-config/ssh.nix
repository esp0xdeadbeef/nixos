{ lib
, relativeRepo
, ...
}:
let
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  services.openssh = {
    enable = true;
    hostKeys = [
      {
        type = "ed25519";
        path = "/persist/etc/ssh/ssh_host_ed25519_key";
      }
      {
        type = "rsa";
        bits = 4096;
        path = "/persist/etc/ssh/ssh_host_rsa_key";
      }
    ];
  };
  users.users.root.openssh.authorizedKeys.keys = sshKeys.trustedKeysFor "s-agents";
  users.users.deadbeef.openssh.authorizedKeys.keys = sshKeys.trustedKeysFor "s-agents";
}
