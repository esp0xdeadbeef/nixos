# k3s preprod control-plane guest (sigma side).
{ profiles, ... }:
let
  vmRoot = builtins.dirOf __curPos.file;
in
{
  imports = [
    (profiles.nixos.containers.k3s-guest {
      environment = "preprod";
      side = "sigma";
      inherit vmRoot;
    })
  ];
}
