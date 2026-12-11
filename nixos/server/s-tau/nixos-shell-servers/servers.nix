{ ... }:
{
  imports = [
    (import ../../nixos-shell-vm-inventory.nix {
      startOnBootInstances = [
        "s-k3s-tau"
        "s-llm-inference"
        "s-mail-classifier"
        "s-test"
      ];
    })
  ];
}
