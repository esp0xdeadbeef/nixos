{ config, lib, ... }:
# Lanzaboote: signed Unified Kernel Images instead of stock systemd-boot.
#
# Why this is a profile. Four hosts wire Lanzaboote, and they had drifted into
# four copies of the same facts -- `boot.lanzaboote.enable`,
# `boot.loader.efi.canTouchEfiVariables`, the "stock systemd-boot must not also
# install itself" guard, and the PKI bundle path -- with the guard repeated
# twice on l-esp (live in hardware/lanzaboote.nix, commented out in
# hardware/bootloader.nix).
#
# The bundle path is shared rather than per host. It had drifted into three
# spellings -- /etc/secureboot (l-esp's README), /persist/var/lib/sbctl
# (l-envil, l-esp) and /persist/etc/secureboot (s-tau, s-sigma) -- but the
# difference was never a decision: `/var/lib/sbctl` is where sbctl itself writes,
# and the servers' provisioning docs create that path and then *copy* it to
# /persist/etc/secureboot only so the old config line finds it. One location,
# defaulted here, means a host has to disagree deliberately.
let
  cfg = config.local.boot.lanzaboote;
in
{
  options.local.boot.lanzaboote = {
    enable = lib.mkEnableOption "Lanzaboote (signed UKIs replacing stock systemd-boot)";

    pkiBundle = lib.mkOption {
      type = lib.types.str;
      default = "/persist/var/lib/sbctl";
      description = ''
        Directory holding the sbctl PKI bundle (db/PK/KEK).

        Defaults to the path `sbctl create-keys` itself writes to, persisted
        from `/var/lib/sbctl`. Override only when the bundle genuinely lives
        somewhere else -- the servers each carry a duplicate under
        /persist/etc/secureboot that exists solely for the old per-host setting.
      '';
      example = "/persist/etc/secureboot";
    };

    autoGenerateKeys = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Run `sbctl create-keys` on first boot instead of requiring the bundle to
        pre-exist. Correct on a laptop whose firmware is put in setup mode by
        hand; the Dell servers import an existing enrolled bundle instead.
      '';
    };

    configurationLimit = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = 12;
      description = ''
        Generations kept in the boot menu, forwarded to
        `boot.loader.systemd-boot.configurationLimit` (Lanzaboote's own limit
        defaults to it).

        12 is one fleet-wide number, chosen against the *smallest* ESP in the
        fleet rather than the largest: l-envil has a 1 GiB ESP where each
        generation costs ~55 MiB of kernel+initrd. Measured after clearing the
        pre-Lanzaboote orphans from l-envil's /boot (591 MiB of dead
        `/boot/kernels` plus a GRUB leftover): 12 generations occupy ~420 MiB,
        leaving ~600 MiB free. The Dell servers have 2 GiB ESPs and would take
        far more, but a single number beats two that must be kept in sync.

        `null` leaves whatever the host already chose.
      '';
    };
  };

  config = lib.mkIf cfg.enable
    {
      # nixpkgs' option is `nullOr int` where null means "no limit", so this
      # forwards the host's choice -- but only when it made one. Assigning `null`
      # unconditionally would be a *definition*, and `profiles.nixos.server.dell-vm-host`
      # already defines 12 for the Dell servers: "defined both null and not null".
      boot.loader.systemd-boot.configurationLimit =
        lib.mkIf (cfg.configurationLimit != null) cfg.configurationLimit;

      # Guard, not a no-op that merely happens to be false today.
      #
      # Lanzaboote only *reads* the systemd-boot loader config (`consoleMode`,
      # `editor`, `configurationLimit`); it never forces `enable` itself. Nothing
      # in this tree enables stock systemd-boot, so this currently evaluates to
      # the option's own `false` default. It is kept so that a future profile
      # turning systemd-boot on cannot make both builders write the same ESP
      # paths: stock systemd-boot writes /boot/loader/entries/*.conf and its own
      # /boot/EFI/systemd/systemd-bootx64.efi, while Lanzaboote writes UKIs to
      # /boot/EFI/Linux and replaces that binary with its own signed build.
      #
      # Plain `false` rather than `mkForce false`: there is no competing
      # definition to outrank, and a future conflict should surface as an
      # evaluation error naming both sides instead of being silently overridden
      # on a bootloader.
      boot.loader.systemd-boot.enable = false;

      boot.loader.efi.canTouchEfiVariables = true;

      boot.lanzaboote = {
        enable = true;
        inherit (cfg) pkiBundle;

        # nixpkgs' Lanzaboote module spells these as submodules -- `{ enable = ...; }`
        # -- not bare booleans, so the profile's bool cannot be assigned directly.
        autoGenerateKeys.enable = cfg.autoGenerateKeys;
      };

      # The systemd initrd is mandatory from 26.11 on: the scripted implementation
      # was removed, so `boot.initrd.systemd.enable` became a
      # `mkRemovedOptionModule` stub whose option object still exists but whose
      # *definition* is a hard evaluation error. On 26.05 and earlier it must be
      # set for the systemd initrd to be used at all.
      #
      # Gated on `lib.trivial.release` rather than `options ? ...`, because the
      # stub defeats introspection: `boot.initrd.systemd.enable` is still present
      # as an option on 26.11, it just cannot be assigned. (Same reasoning as
      # `profiles/nixos/impermanence/nixos.nix`.)
      #
      # The gate must emit NO definition at all on 26.11, not `mkIf false true`:
      # `mkRemovedOptionModule` throws on the mere presence of a definition, and a
      # disabled `mkIf` is still a definition. `mkIf false` used to be tolerated
      # because the removed-option stub only rejected *eager* values; on 26.11 it
      # rejects the definition itself, which is why every Lanzaboote host failed
      # with "Scripted initrd has been removed" until this became `optionalAttrs`.
      #
      # This lives here because every Lanzaboote host needs the systemd initrd for
      # its signed UKIs; hosts must not repeat it, and must not have to rediscover
      # the 26.11 removal when they move release.
    }
  // lib.optionalAttrs (lib.versionOlder lib.trivial.release "26.11") {
    boot.initrd.systemd.enable = true;
  };
}
