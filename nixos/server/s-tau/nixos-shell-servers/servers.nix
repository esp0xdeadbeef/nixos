{ ... }:
{
  imports = [
    (import ../../nixos-shell-vm-inventory.nix {
      # TEMPORARY (validation only, reverted immediately after the check):
      # the s-router-neon-new guest does not evaluate in the current flake.
      excludeInstances = [
        "s-router-neon-new"
        "s-router-nixos"
        "s-router-test-clients"
      ];

      startOnBootInstances = [
        "s-llm-inference"
        "s-mail-classifier"
        "s-test"
      ];
    })
  ];
}
