{ config
, pkgs
, lib
, sops
, ...
}:

{
  boot.supportedFilesystems = [ "nfs" ];
  environment.systemPackages = [ pkgs.nfs-utils ];

  sops.secrets = {
    "nas-ip" = { };
  };

  systemd.tmpfiles.rules = [
    "d /mnt/nas 0755 root root -"
    "d /mnt/nas/private 0755 root root -"
  ];

  systemd.services.generate-nas-units = {
    description = "Generate the private NAS NFS automount unit from SOPS";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.coreutils
      pkgs.systemd
    ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "generate-nas-automounts" ''
        set -euo pipefail
        echo "[generate-nas-units] Reading secrets and generating units..."

        read_secret() { tr -d '\r\n' < "$1"; }

        host="$(read_secret '${config.sops.secrets."nas-ip".path}')"

        mkdir -p /mnt/nas/private

        cat > /run/systemd/system/mnt-nas-private.mount <<EOF
        [Unit]
        Description=NFS mount (private)
        After=network-online.target
        Wants=network-online.target

        [Mount]
        What=$host:/k3s-backup
        Where=/mnt/nas/private
        Type=nfs4
        Options=vers=4.1,soft,timeo=30,retrans=2

        [Install]
        WantedBy=multi-user.target
        EOF

        cat > /run/systemd/system/mnt-nas-private.automount <<EOF
        [Unit]
        Description=Automount NFS (private)
        After=network-online.target

        [Automount]
        Where=/mnt/nas/private
        TimeoutIdleSec=60

        [Install]
        WantedBy=multi-user.target
        EOF

        systemctl stop mnt-nas-private.automount mnt-nas-private.mount 2>/dev/null || true
        rm -f /run/nas.creds
        systemctl daemon-reload
        systemctl start mnt-nas-private.automount
        echo "[generate-nas-units] Automounts active."
      '';
    };
  };
}
