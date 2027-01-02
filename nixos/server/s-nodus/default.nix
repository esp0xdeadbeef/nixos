{ ... }:

{
  imports = [
    (import ./host.nix { routerModule = ./cobalt-router.nix; })
    ./cobalt-router-new.nix
  ];

  # Restore the non-default cobalt-router-new entry in the systemd-boot menu.
  local.cobaltRouterNew.enableSpecialisation = true;
}
