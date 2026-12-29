{ config, lib, pkgs, ... }:

# The consumer's side of the board-kernel contract.
#
# inputs.nixos-hardware's bananapi/bpi-r4-pro deliberately does NOT pin the
# kernel: it applies its MT7988 delta to `hardware.bananapi.bpi-r4-pro.kernel
# .baseKernel`, which defaults to nixpkgs' tracking `linux_6_18`.  The delta is
# rebased onto ONE point release and rejects hunks on a different one (verified
# on 6.18.66), so the version is chosen here, by the consumer.
#
# 6.18.55 is what `linux.nix` in the board profile and `patches/mt7988-net/` are
# rebased on, so pin exactly that.  Bumping it means regenerating those patches:
# they are one unit of work.
let
  # The package set whose artifacts are built FOR THE BOARD.  `pkgs` is the
  # BUILD set on a cross evaluation, so take the kernel from pkgsCross; on a
  # native aarch64 host this is `pkgs` itself.
  kernelPkgs = pkgs.pkgsCross.aarch64-multiplatform or pkgs;
in
{
  hardware.bananapi.bpi-r4-pro.kernel.baseKernel = kernelPkgs.linux_6_18.override (prev: {
    # mainline.nix applies args.argsOverride AFTER the json-derived version/src,
    # which is why this works and `linux_6_18.override { version = ...; }`
    # alone does not.  Keep `src` here: the version and the tarball are one
    # statement.
    argsOverride = {
      version = "6.18.55";
      modDirVersion = "6.18.55";
      src = pkgs.fetchurl {
        url = "mirror://kernel/linux/kernel/v6.x/linux-6.18.55.tar.xz";
        hash = "sha256-9BBjgGGhZcEvQquHHS8/zVJVFTWbX67ugJac/4RSTfk=";
      };
    };
  });

  # qemu's GUI backends pull in gtk3/sdl3 -> ibus, and ibus does not
  # cross-compile (its Vala engine cannot find the freshly built `ibus-1.0`
  # GIR: "Package `ibus-1.0' not found in specified Vala API directories").
  # That one failure cascades through sdl2-compat -> qemu ->
  # nixos-shell-vm-manager, so `-cross-x86_64` cannot build at all.
  #
  # These boards run their guests with `-nographic`, so the GUI backends are
  # dead weight. Disable them for cross builds only: native builds keep the
  # unchanged qemu and its binary-cache hits.
  #
  # `overlays/modifications.nix` carries the same workaround for the hosts that
  # import `profiles.nixos.nixpkgs.local-overlays`; s-nodus does not, hence this
  # local copy. Remove both once ibus cross-compiles with introspection.
  nixpkgs.overlays = lib.optionals (config.nixpkgs.buildPlatform != null) [
    (final: prev: {
      qemu = prev.qemu.override {
        sdlSupport = false;
        gtkSupport = false;
      };

      spandsp3 = prev.spandsp3.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
        postPatch =
          (old.postPatch or "")
          + ''
            substituteInPlace src/Makefile.am \
              --replace-warn '$(CC_FOR_BUILD) -o make_' '$(CC_FOR_BUILD) -I${prev.lib.getDev prev.libtiff}/include -I${prev.lib.getDev prev.libjpeg}/include -I${prev.lib.getDev prev.libxml2}/include -I${prev.lib.getDev prev.libxml2}/include/libxml2 -I${prev.lib.getDev prev.audiofile}/include -I${prev.lib.getDev prev.libsndfile}/include -o make_'
          '';
      });

      # Container packages under cross include yascreen, whose Makefile.main
      # calls bare gcc-ar/gcc-ranlib; the cross stdenv only provides the
      # target-prefixed names. s-nodus does not import local-overlays, so keep
      # the same workaround as overlays/modifications.nix here.
      yascreen = prev.yascreen.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
        postPatch =
          (old.postPatch or "")
          + ''
            substituteInPlace Makefile.main \
              --replace-warn 'gcc-ar' '${prev.stdenv.cc.targetPrefix}gcc-ar' \
              --replace-warn 'gcc-ranlib' '${prev.stdenv.cc.targetPrefix}gcc-ranlib'
          '';
        preBuild =
          (old.preBuild or "")
          + ''
            mkdir -p "$TMPDIR/crossbin"
            for t in strip ar ranlib gcc-ar gcc-ranlib nm objcopy objdump readelf; do
              ln -sf ${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}$t "$TMPDIR/crossbin/$t" 2>/dev/null || true
            done
            export PATH="$TMPDIR/crossbin:$PATH"
          '';
      });

      # Same FRR cross-build shebang workaround as overlays/modifications.nix;
      # s-nodus does not import local-overlays, so keep the local copy here.
      frr = prev.frr.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
        postFixup = (old.postFixup or "") + ''
          HOST_PATH="${prev.bash}/bin" patchShebangs --host --update $out/bin $out/libexec
          while IFS= read -r file; do
            magic=
            IFS= read -r -n 2 magic < "$file" 2>/dev/null || true
            [ "$magic" = '#!' ] || continue
            line=
            IFS= read -r line < "$file" || true
            interp=''${line#??}
            interp=''${interp%% *}
            case "$interp" in
              /nix/store/*) ;;
              *)
                echo "frr cross-build: unpatched shebang in $file: $line" >&2
                exit 1
                ;;
            esac
          done < <(find $out/bin $out/libexec -type f)
        '';
      });
    })
  ];
}
