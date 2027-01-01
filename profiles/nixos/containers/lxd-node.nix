# Stable, self-updating LXD container base.
#
# The container owns only its image and its /nix store; updates are ordinary
# NixOS system closures built from this repo, bundled outside the container and
# dropped into the shared updates directory. The updater imports the closure,
# switches the boot generation, deletes the bundle and reboots. It never reads
# the NAS host filesystem or the homes share; only the explicitly mounted
# updates directory is visible.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  cfg = config.local.lxdNode;
  # QTS 5.10 returns EFAULT instead of EINVAL/ENOSYS for runc's fchmodat2
  # device-node probe; the upstream fallback only handles EINVAL/EOPNOTSUPP.
  patchedRunc = pkgs.runc.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      (relativeRepo.sourcePath "patches/runc-fchmodat2-efault-fallback.patch")
    ];
  });
  patchedMoby = pkgs.docker.moby.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      rm -f "$out/libexec/docker/runc"
      ln -s ${patchedRunc}/bin/runc "$out/libexec/docker/runc"
    '';
  });
  dockerPackage = pkgs.docker.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      rm -f "$out/bin/dockerd" "$out/bin/dockerd-rootless"
      rm -f "$out/etc/systemd/system/docker.service" "$out/etc/systemd/system/docker.socket"
      ln -s ${patchedMoby}/bin/dockerd "$out/bin/dockerd"
      ln -s ${patchedMoby}/bin/dockerd-rootless "$out/bin/dockerd-rootless"
      ln -s ${patchedMoby}/etc/systemd/system/docker.service "$out/etc/systemd/system/docker.service"
      ln -s ${patchedMoby}/etc/systemd/system/docker.socket "$out/etc/systemd/system/docker.socket"
    '';
  });
  updater = pkgs.writeShellApplication {
    name = "lxd-node-updater";
    runtimeInputs = with pkgs; [
      coreutils
      findutils
      gnutar
      gzip
      nix
      systemd
    ];
    text = ''
      set -euo pipefail
      shopt -s nullglob
      updates=${lib.escapeShellArg cfg.updatesDir}
      install -d -m 0777 "$updates"
      chmod 0777 "$updates"

      for bundle in "$updates"/*.tar.gz; do
        [[ -f "$bundle" ]] || continue
        echo "lxd-node-updater: applying $bundle"
        tmp=$(mktemp -d)
        cleanup() { rm -rf "$tmp"; }
        trap cleanup EXIT

        if ! tar -xzf "$bundle" -C "$tmp" \
          || [[ ! -s "$tmp/system-path" ]] \
          || [[ ! -s "$tmp/store-export" ]]; then
          echo "lxd-node-updater: invalid bundle $bundle" >&2
          mv -f "$bundle" "$bundle.failed" || true
          continue
        fi

        system=$(tr -d '\r\n' < "$tmp/system-path")
        if [[ "$system" != /nix/store/*-nixos-system-* ]]; then
          echo "lxd-node-updater: bad system path in $bundle" >&2
          mv -f "$bundle" "$bundle.failed" || true
          continue
        fi

        if ! nix-store --import < "$tmp/store-export"; then
          echo "lxd-node-updater: store import failed for $bundle" >&2
          mv -f "$bundle" "$bundle.failed" || true
          continue
        fi
        if [[ ! -x "$system/init" ]]; then
          echo "lxd-node-updater: closure missing $system/init" >&2
          mv -f "$bundle" "$bundle.failed" || true
          continue
        fi

        nix-env -p /nix/var/nix/profiles/system --set "$system"
        ln -sfn "$system/init" /sbin/init
        rm -f "$bundle"
        trap - EXIT
        cleanup
        echo "lxd-node-updater: rebooting into $system"
        systemctl reboot
        exit 0
      done
    '';
  };

in
{
  options.local.lxdNode = {
    enable = lib.mkEnableOption "self-updating LXD container node";

    shareMount = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/qnap-node";
      description = "Host-mounted NAS share visible inside the container.";
    };

    updatesDir = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.shareMount}/updates";
      description = "Directory on the share where update bundles are dropped.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/lxd-node";
      description = "Local container state directory (not on the NAS share).";
    };

    credentialsDir = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.shareMount}/credentials";
      description = "Container-scoped credential directory on the qnap-node share (never QNAP host credentials).";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.isContainer = true;

    networking.useDHCP = false;
    networking.useNetworkd = true;
    networking.useHostResolvConf = false;
    systemd.network.networks."10-eth0" = {
      matchConfig.Name = "eth0";
      networkConfig = {
        DHCP = "ipv4";
        IPv6AcceptRA = true;
      };
      linkConfig.RequiredForOnline = "routable";
    };

    services.openssh.enable = true;
    services.openssh.startWhenNeeded = true;
    services.openssh.settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
    networking.firewall.enable = true;
    networking.firewall.allowedTCPPorts = [ 22 ];
    networking.firewall.checkReversePath = lib.mkForce false;

    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];

    # Nested containers run inside this LXD container; the LXD instance
    # itself needs security.nesting=true and the device passes documented in
    # docs/qnap-node-lxd.md.
    virtualisation.docker.enable = true;
    virtualisation.docker.package = dockerPackage;
    # QTS' 5.10 kernel does not provide nftables for the container's iptables
    # bridge/NAT setup; keep nested containers usable over host networking.
    virtualisation.docker.daemon.settings = {
      iptables = false;
      ip6tables = false;
      bridge = "none";
      ip-forward = false;
      ip-masq = false;
    };

    system.build.lxdNodeUpdateSystem =
      config.system.build.images.lxc.passthru.config.system.build.toplevel;

    environment.systemPackages = with pkgs; [
      curl
      git
      gnutar
      gzip
      jq
      nix
    ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0755 root root -"
    ];

    systemd.services.lxd-node-updater = {
      description = "Apply the next LXD node system update bundle";
      unitConfig.RequiresMountsFor = [ cfg.shareMount ];
      path = [ updater ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe updater;
      };
    };

    systemd.timers.lxd-node-updater = {
      description = "Poll for LXD node system update bundles";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "15s";
        OnUnitActiveSec = "15s";
        AccuracySec = "5s";
      };
    };
  };
}
