{ pkgs, profiles, ... }:
{
  services.ollama = {
    enable = true;
    package = pkgs.ollamaForHost;
    #acceleration = "cuda";

    loadModels = profiles.nixos.llm.model-sets.heavy;

    host = "0.0.0.0";
  };

  networking.firewall.interfaces.podman0.allowedTCPPorts = [ 11434 ];
  # The libvirt test sandbox (192.168.122.0/24) reaches host Ollama over the
  # bridge only; do not expose 11434 on the Wi-Fi/LAN interface.
  networking.firewall.interfaces.virbr0.allowedTCPPorts = [ 11434 ];
}
