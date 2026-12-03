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
      # TEMPORARY: s-router-neon-new, s-router-cobalt-new and s-router-nixos do
      # not render. neon-new and cobalt-new fail FS-310 lane/role conformance
      # (and cobalt-new trips a removed nixpkgs option,
      # containers.*.extraVeths.*.interface); s-router-nixos fails
      # FS-310-HDS-010-SDS-010-SMS-120 -- lane 'client-edge' on
      # 'p2p-downstream-selector-policy--access-client-edge' publishes tableId
      # 1002 while its canonical routes install 1001. All three pre-date this
      # branch (they reproduce at 438c448a). Because the inventory derives every
      # instance image from its nixosConfiguration
      # (`image = self.nixosConfigurations.${vm.name}...`), one broken instance
      # makes the whole host unbuildable -- including a plain boot/reboot test,
      # which is what this exclusion is for. s-router-nixos is currently running
      # and enabled: excluding it removes its unit, so it stops on the next
      # switch and stays down until this list is emptied.
      excludeInstances = [
        "s-router-neon-new"
        "s-router-cobalt-new"
        "s-router-nixos"
      ];
    })
  ];
}
