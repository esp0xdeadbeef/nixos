# k3s on the general VM profile -- nothing special, so it builds like s-infra.
{ profiles, ... }:
{
  imports = [ profiles.nixos.containers.k3s ];
  local.k3s.enable = true;
  local.k3s.role = "agent";
}
