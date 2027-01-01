{ config
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
# Dedicated low-priority VM for non-P0/P1 bug work and non-blocking tests.
# It carries no prod secrets and is never started on boot; the hypervisor's
# testing-lane policy starts/stops it on demand through the existing
# nixos-shell-vm-manager service unit.
{
  imports = [
    profiles.nixos.ssh.deadbeef-authorized-keys
    profiles.nixos.ssh.s-agents-authorized-keys
    profiles.nixos.nixos-shell-host.common
  ];

  local.nixosShellHost.secrets.enable = false;
  local.users.primary.name = "deadbeef";

  users.users.deadbeef = {
    isNormalUser = true;
    hashedPassword = "!";
    extraGroups = [ "wheel" ];
    shell = pkgs.zsh;
  };
  programs.zsh.enable = true;
  security.sudo.wheelNeedsPassword = false;

  services.qemuGuest.enable = true;
  networking.firewall.allowedTCPPorts = [ 22 ];
  services.openssh.enable = true;

  # User-mode networking only: the VM must not attach to vmbr1/vmbr4 or any
  # prod L2 to do a test.
  virtualisation = {
    cores = lib.mkForce 2;
    memorySize = lib.mkForce (4 * 1024);
    diskSize = lib.mkForce (10 * 1024);
    qemu.networkingOptions = lib.mkForce [
      "-nic"
      "user,model=virtio-net-pci"
    ];
  };

  nixos-shell.mounts = {
    mountHome = false;
    mountNixProfile = false;
  };

  environment.systemPackages = with pkgs; [
    git
    jq
    nix
    nixpkgs-fmt
    python3
  ];

  system.stateVersion = "26.05";
}
