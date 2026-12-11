{ relativeRepo
, lib
, config
, profiles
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
  _module.args.vmRoot = vmRoot;

  # The role lives here, the wiring lives in the profile: there is no reason for
  # a one-option file when `profiles.nixos.containers.k3s` already exists.
  local.k3s = {
    enable = true;
    role = "agent";
    serverAddr = "https://100.64.0.21:6443";
  };


  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    ./overwrites.nix
    ./container-settings.nix
    profiles.nixos.containers.k3s
  ];
}
