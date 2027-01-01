# Seed the k3s agent guest's SOPS identity from this host's store.
#
# The guest's /persist is a subdirectory of this host's /persist
# (/persist/vm-persists/s-k3s-sigma), so wiping the guest share also removes
# root/.config/sops/age/keys.txt. Without that file sops-nix installs nothing
# inside the guest — no nebula certificate, no cluster token, no rendered
# manifests — and the VM comes up healthy but unable to join or serve anything.
# The identity is derived from the guest's SSH host key, which is kept encrypted
# for this host in secrets/s-sigma-k3s-guests.yaml; writing it before the VM
# starts makes a wiped guest rebuild from the configuration instead of needing a
# hand-seeded key.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  secret = config.sops.secrets."s-k3s-sigma-age-identity";
  guestKeys = "/persist/vm-persists/s-k3s-sigma/root/.config/sops/age/keys.txt";
in
{
  sops.secrets."s-k3s-sigma-age-identity" = {
    sopsFile = relativeRepo.sourcePath "secrets/s-sigma-k3s-guests.yaml";
    key = "s-k3s-sigma-age-identity";
    owner = "root";
    group = "root";
    mode = "0400";
  };

  sops.secrets."s-k3s-sigma-prod-age-identity" = {
    sopsFile = relativeRepo.sourcePath "secrets/s-sigma-k3s-prod-guests.yaml";
    key = "s-k3s-sigma-prod-age-identity";
    owner = "root";
    group = "root";
    mode = "0400";
  };

  sops.secrets."s-k3s-sigma-testing-age-identity" = {
    sopsFile = relativeRepo.sourcePath "secrets/s-sigma-k3s-guests.yaml";
    key = "s-k3s-sigma-testing-age-identity";
    owner = "root";
    group = "root";
    mode = "0400";
  };

  systemd.services.install-s-k3s-sigma-age-identity = {
    description = "Seed the k3s agent guest's SOPS identity";
    wantedBy = [ "s-k3s-sigma-vm.service" ];
    before = [ "s-k3s-sigma-vm.service" ];
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    path = [ pkgs.coreutils ];
    script = ''
      set -euo pipefail
      dst=${lib.escapeShellArg guestKeys}
      src=${lib.escapeShellArg secret.path}
      install -d -m 0700 "$(dirname "$dst")"
      if [ -s "$dst" ]; then
        if [ "$(tr -d '\n' < "$dst")" = "$(tr -d '\n' < "$src")" ]; then
          echo "k3s guest SOPS identity already in place"
        else
          echo "WARNING: k3s guest SOPS identity differs from the provisioned one; leaving it" >&2
        fi
        exit 0
      fi
      install -m 0600 "$src" "$dst"
      echo "seeded k3s guest SOPS identity"
    '';
  };

  systemd.services.install-s-k3s-sigma-prod-age-identity = {
    description = "Seed the production k3s server guest's SOPS identity";
    wantedBy = [ "s-k3s-sigma-prod-vm.service" ];
    before = [ "s-k3s-sigma-prod-vm.service" ];
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    path = [ pkgs.coreutils ];
    script = ''
      set -euo pipefail
      dst=/persist/vm-persists/s-k3s-sigma-prod/root/.config/sops/age/keys.txt
      src=${config.sops.secrets."s-k3s-sigma-prod-age-identity".path}
      install -d -m 0700 "$(dirname "$dst")"
      if [ -s "$dst" ]; then
        exit 0
      fi
      install -m 0600 "$src" "$dst"
      echo "seeded s-k3s-sigma-prod SOPS identity"
    '';
  };

  systemd.services.install-s-k3s-sigma-testing-age-identity = {
    description = "Seed the testing k3s server guest's SOPS identity";
    wantedBy = [ "s-k3s-sigma-testing-vm.service" ];
    before = [ "s-k3s-sigma-testing-vm.service" ];
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    path = [ pkgs.coreutils ];
    script = ''
      set -euo pipefail
      dst=/persist/vm-persists/s-k3s-sigma-testing/root/.config/sops/age/keys.txt
      src=${config.sops.secrets."s-k3s-sigma-testing-age-identity".path}
      install -d -m 0700 "$(dirname "$dst")"
      if [ -s "$dst" ]; then
        exit 0
      fi
      install -m 0600 "$src" "$dst"
      echo "seeded s-k3s-sigma-testing SOPS identity"
    '';
  };
}
