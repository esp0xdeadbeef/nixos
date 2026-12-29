{ ... }:
{
  imports = [
    (import ../../nixos-shell-vm-inventory.nix {
      # One hour after sigma: both k3s control-plane VMs are external etcd
      # members, so host auto-upgrade must never roll them simultaneously.
      autoRolloutInstances = [ "s-k3s-tau" ];
      autoRolloutSchedule = "*-*-* 01,05,09,13,17,21:00:00";
      startOnBootInstances = [
        "s-k3s-tau"
        "s-k3s-tau-prod"
        "s-k3s-tau-testing"
        "s-llm-inference"
        "s-mail-classifier"
        "s-test"
      ];
    })
  ];
}
