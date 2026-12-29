{ ... }:
{
  imports = [
    (import ../../nixos-shell-vm-inventory.nix {
      # Preserve the legacy host's automatic-start authority during migration.
      # Roll out sigma before tau (see s-tau): the one-hour offset keeps the
      # external etcd members from restarting at the same time.
      autoRolloutInstances = [ "s-k3s-sigma" ];
      autoRolloutSchedule = "*-*-* 00,04,08,12,16,20:00:00";
      startOnBootInstances = [
        "s-k3s-sigma"
        "s-k3s-sigma-prod"
        "s-k3s-sigma-testing"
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
    })
  ];
}
