{ ... }:
{
  imports = [
    (import ../../nixos-shell-vm-inventory.nix {
      # Preserve the legacy host's automatic-start authority during migration.
      startOnBootInstances = [
        "s-infra"
        "s-nebula"
        "s-agents"
        "s-router-clab"
        "s-router-nixos"
        "s-router-test-clients"
        "s-router-vpn-egress"
        "s-gameserver"
        "s-test"
      ];
      # TEMPORARY: s-router-neon-new and s-router-cobalt-new do not render.
      # Both fail FS-310 render conformance (neon-new: lane 'access-vlan2'
      # publishes tableId 1001 vs canonical 1002; cobalt-new: 'ens3' carries no
      # explicit roles.wan fact), and cobalt-new additionally trips a removed
      # nixpkgs option, containers.*.extraVeths.*.interface. Because the
      # inventory derives every instance image from its nixosConfiguration
      # (`image = self.nixosConfigurations.${vm.name}...`), a single broken
      # instance makes this whole host unbuildable -- including a plain boot /
      # reboot test. Excluding them here keeps s-sigma buildable while those
      # renders are fixed; delete this list to bring the instances back.
      excludeInstances = [
        "s-router-neon-new"
        "s-router-cobalt-new"
      ];
    })
  ];
}
