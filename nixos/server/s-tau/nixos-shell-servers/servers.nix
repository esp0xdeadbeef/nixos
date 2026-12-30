{ ... }:
{
  imports = [
    (import ../../nixos-shell-vm-inventory.nix {
      # Keep s-sigma's k3s guests out of this host's generation closure.
      excludeInstances = [ "s-k3s-sigma" "s-k3s-sigma-prod" "s-k3s-sigma-testing" ];
      # One hour after sigma: both k3s control-plane VMs are external etcd
      # members, so host auto-upgrade must never roll them simultaneously.
      autoRolloutInstances = [ "s-k3s-tau" ];
      autoRolloutSchedule = "*-*-* 01,05,09,13,17,21:00:00";
      # Only prod/required services boot here. Preprod/testing VMs are
      # non-prod and start on demand through `testing-lane`.
      startOnBootInstances = [
        "s-k3s-tau-prod"
        "s-llm-inference"
        "s-mail-classifier"
      ];
    })
  ];
}
