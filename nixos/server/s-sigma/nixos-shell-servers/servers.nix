{ ... }:
{
  imports = [
    (import ../../nixos-shell-vm-inventory.nix {
      # Keep s-tau's k3s guests out of this host's generation closure.
      excludeInstances = [ "s-k3s-tau" "s-k3s-tau-prod" "s-k3s-tau-testing" ];
      # Preserve the legacy host's automatic-start authority during migration.
      # Roll out sigma before tau (see s-tau): the one-hour offset keeps the
      # external etcd members from restarting at the same time.
      autoRolloutInstances = [ "s-k3s-sigma" ];
      autoRolloutSchedule = "*-*-* 00,04,08,12,16,20:00:00";
      # Only prod/required services plus the P0 worker boot here. Non-prod and
      # test VMs are disabled on boot by local.testingLane and started on
      # demand with `testing-lane start <vm>`; the -new SAT VMs are exempt.
      startOnBootInstances = [
        "s-k3s-sigma-prod"
        "s-infra"
        "s-nebula"
        "s-agents"
        "s-router-vpn-egress"
        "s-gameserver"
      ];
    })
  ];

  # One dedicated low-priority VM for non-P0/P1 work lives on s-sigma.  It is
  # never in startOnBootInstances; see profiles/nixos/testing-lane.nix.
  local.testingLane.enable = true;
}
