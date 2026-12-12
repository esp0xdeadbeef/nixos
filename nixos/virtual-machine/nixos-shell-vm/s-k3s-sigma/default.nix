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
  # Same as the server guest: the manager boots the kernel directly.
  boot.loader.grub.enable = lib.mkForce false;
  boot.loader.systemd-boot.enable = lib.mkForce false;

  # Same sops wiring as the server guest: without the systemd activation mode no
  # installer unit is generated and /run/secrets stays empty.
  sops.age.keyFile = "/persist/root/.config/sops/age/keys.txt";
  sops.age.sshKeyPaths = [ ];
  sops.useSystemdActivation = true;

  # An agent needs the cluster's node token; it is a secret, so it comes from
  # SOPS rather than being embedded in the store path of a flag.
  sops.secrets.k3s-node-token = {
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-sigma.yaml";
    restartUnits = [ "k3s.service" ];
  };

  local.k3s = {
    enable = true;
    role = "agent";
    tokenFile = config.sops.secrets.k3s-node-token.path;
    serverAddr = "https://100.64.0.21:6443";
  };


  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    profiles.nixos.containers.k3s
  ];
}
