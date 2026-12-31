{ config, lib, ... }:
let
  cfg = config.local.sopsInstall;
  # sops-nix supports both age.keyFile and age.sshKeyPaths; the generated user
  # unit's key gate must look at every configured source, not only keyFile
  # (which is empty/null on hosts that configure sshKeyPaths, e.g. s-agents).
  keyFiles = lib.unique (
    lib.filter (path: builtins.isString path && path != "") (
      [ config.sops.age.keyFile ] ++ config.sops.age.sshKeyPaths
    )
  );
  ageKeyFiles =
    if keyFiles != [ ] then keyFiles
    else [ "${config.home.homeDirectory}/.config/sops/age/keys.txt" ];
  installer = builtins.head config.systemd.user.services.sops-nix.Service.ExecStart;
in
{
  # Install this user's SOPS secrets during the home-manager activation itself,
  # using the exact script the generated user unit would run, instead of relying
  # on the `sops-nix` *user* systemd unit to start at boot.
  #
  # Why the unit is not enough: on a host whose HOME is impermanence-managed
  # (or whose sops key lives under /persist), the unit's
  # `default.target.wants/sops-nix.service` symlink is itself created by this
  # activation. The user systemd manager has already computed default.target by
  # then, so it never loads the unit, the oneshot never runs, and no secret is
  # installed -- every sops-backed environment variable (API keys, etc.) is
  # silently missing after a reboot. Running the installer here, synchronously,
  # makes secret installation a property of activation, which always runs.
  #
  # The installer is gated on the age key: when the key lives on a mount that is
  # not ready yet, activation must skip cleanly rather than fail the whole
  # generation.
  options.local.sopsInstall.enable = lib.mkEnableOption ''
    install SOPS user secrets during home-manager activation instead of only
    via the sops-nix user systemd unit (needed when HOME is impermanence-managed
    or the age key lives on a late-mounted path)
  '';

  config = lib.mkIf cfg.enable {
    home.activation.applyUserSopsSecrets = ''
      installer=${lib.escapeShellArg (toString installer)}
      key_candidates=(${lib.concatMapStringsSep " " (path: lib.escapeShellArg path) ageKeyFiles})
      key_file=""
      for candidate in "''${key_candidates[@]}"; do
        if [ -r "$candidate" ]; then
          key_file="$candidate"
          break
        fi
      done
      # sops-install-secrets needs a runtime directory. This activation also runs
      # from the system-level home-manager service at boot, where XDG_RUNTIME_DIR
      # is not exported, so provide it for the installer's own process only.
      if [ -n "$key_file" ]; then
        run env XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" "$installer"
      else
        echo "applyUserSopsSecrets: none of ''${key_candidates[*]} present; skipping sops install" >&2
      fi
    '';
  };
}
