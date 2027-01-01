# k3s prod control-plane guest (sigma side).
{ profiles, ... }:
let
  vmRoot = builtins.dirOf __curPos.file;
in
{
  imports = [
    (profiles.nixos.containers.k3s-guest {
      environment = "prod";
      side = "sigma";
      inherit vmRoot;
    })
    profiles.nixos.mail.status-digest
  ];

  # Read-only admin-app status-snapshot monitor/recovery and scoped daily digest.
  local.mail.statusDigest = {
    enable = true;
    environment = "prod";
    context = "s-k3s-sigma-prod";
  };
}
