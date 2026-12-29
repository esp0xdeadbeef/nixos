{ relativeRepo
, lib
, config
, ...
}:
let
  vmRoot =
    let
      file = __curPos.file;
    in
    builtins.dirOf file;
in
{
  local.ssh.authorizedKeysCleanup.enable = true;

  _module.args.vmRoot = vmRoot;

  imports = [
    (relativeRepo.module "profiles/nixos/ssh/authorized-keys-cleanup.nix")
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    ./container
    ./container-new
    ./nebula-node
    ./network-host.nix
  ];
}
