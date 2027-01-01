{ inputs }: final: prev:
let
  # Meson packages that build a native helper need a build-machine compiler and
  # glib's code generators on PATH; the cross stdenv provides neither, and the
  # generators live in glib.dev, not glib.out.
  mesonBuildTools =
    let
      buildPkgs = import inputs.nixpkgs-unstable { system = prev.stdenv.buildPlatform.system; };
    in
    prev.lib.optionalString (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) ''
      mkdir -p "$TMPDIR/buildcc"
      ln -sf ${buildPkgs.stdenv.cc}/bin/cc "$TMPDIR/buildcc/cc"
      ln -sf ${buildPkgs.stdenv.cc}/bin/c++ "$TMPDIR/buildcc/c++"
      for t in ar gcc-ar ranlib gcc-ranlib; do
        ln -sf ${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}$t "$TMPDIR/buildcc/$t" 2>/dev/null || true
      done
      for t in gdbus-codegen glib-mkenums glib-compile-resources glib-compile-schemas glib-genmarshal; do
        ln -sf ${buildPkgs.glib.dev}/bin/$t "$TMPDIR/buildcc/$t" 2>/dev/null || true
      done
      export PATH="$TMPDIR/buildcc:$PATH"
    '';

  libvirtCredentialInit = final.writeShellScript "virt-secret-init-encryption-workaround" ''
    set -euo pipefail

    key=/var/lib/libvirt/secrets/secrets-encryption-key
    conf=/var/lib/libvirt/secret.conf

    ${final.coreutils}/bin/install -d -m 0700 -o root -g root "$(${final.coreutils}/bin/dirname "$key")"

    if [ -e "$key" ] && [ "$(${final.coreutils}/bin/stat -c %s "$key")" != 32 ]; then
      ${final.coreutils}/bin/mv -f "$key" "$key.invalid-raw-key.$(${final.coreutils}/bin/date +%s)"
    fi

    if [ ! -e "$key" ]; then
      ${final.coreutils}/bin/dd if=/dev/urandom of="$key" bs=32 count=1 status=none
    fi

    ${final.coreutils}/bin/chown root:root "$key"
    ${final.coreutils}/bin/chmod 0400 "$key"

    ${final.coreutils}/bin/printf 'secrets_encryption_key = "%s"\n' "$key" > "$conf.tmp"
    ${final.coreutils}/bin/install -m 0644 -o root -g root "$conf.tmp" "$conf"
    ${final.coreutils}/bin/rm -f "$conf.tmp"
  '';
in
{
  xlayoutdisplay =
    let
      expectedVersion = "1.5.1";
      actualVersion = prev.xlayoutdisplay.version or (final.lib.getVersion prev.xlayoutdisplay.name);
    in
    assert final.lib.assertMsg (actualVersion == expectedVersion)
      "xlayoutdisplay overlay expects ${expectedVersion}, got ${actualVersion}; review patches/xlayoutdisplay-max-resolution.patch before updating xlayoutdisplay.";
    prev.xlayoutdisplay.overrideAttrs (old: {
      patches =
        (old.patches or [ ])
          ++ [
          # Keep patches as narrow source dependencies so unrelated repository
          # changes do not force this package to rebuild.
          ../patches/xlayoutdisplay-max-resolution.patch
          ../patches/xlayoutdisplay-display-selectors.patch
        ];
    }
    // prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
      # xlayoutdisplay's Makefile calls bare `g++`/`cc`/`pkg-config` from PATH,
      # and under cross both of those resolve to build-time tools that are the
      # wrong platform:
      #
      #   - the cross stdenv only provides `aarch64-unknown-linux-gnu-g++`, so
      #     the bare name is missing: "g++: command not found" (exit 127);
      #   - `pkg-config` in nativeBuildInputs is the *host* wrapper
      #     (`aarch64-unknown-linux-gnu-pkg-config-wrapper`), so executing it on
      #     the x86_64 builder also fails with "command not found" -- the same
      #     splice mistake as `perl.mini` and `pythoncheck.sh`. Even with a
      #     working pkg-config the link then fails on X11 symbols
      #     ("undefined reference to `XCloseDisplay'").
      #
      # Supply prefixed toolchain symlinks under the bare names, use the
      # build-platform pkg-config, and point it at the host .pc files.
      # Every spliced view of `pkg-config` in a cross package set is the
      # aarch64 wrapper (`final.buildPackages`, `final.pkgsBuildHost` and the
      # stdenv's own nativeBuildInputs all resolve to
      # `aarch64-unknown-linux-gnu-pkg-config-wrapper`), so the only way to get
      # an x86_64 one is a native instantiation.
      nativeBuildInputs = [ (import inputs.nixpkgs-unstable { system = prev.stdenv.buildPlatform.system; }).pkg-config ];
      preBuild =
        (old.preBuild or "")
          + ''
          mkdir -p "$TMPDIR/xtools"
          for t in gcc g++ cpp cc c++; do
            ln -sf ${prev.stdenv.cc}/bin/${prev.stdenv.cc.targetPrefix}$t "$TMPDIR/xtools/$t" 2>/dev/null || true
          done
          export PATH="$TMPDIR/xtools:$PATH"
          export PKG_CONFIG_PATH="${prev.libx11.dev}/lib/pkgconfig:${prev.libxrandr.dev}/lib/pkgconfig:${prev.libxcursor.dev}/lib/pkgconfig:$PKG_CONFIG_PATH"
        '';
    });

  # `pkgs.writers` builds its `check` helpers (e.g. `pythoncheck.sh` for
  # `writePyPy3`/`writePython3`) inside `makeScriptWriter`'s build-time
  # `pkgs.runCommandLocal`, but `scripts.nix` resolves their shebang interpreter
  # out of `pkgs` -- the *host* package set. Under a cross build
  # (`-cross-x86_64` hosts) that is an aarch64 `dash`, which the x86_64 builder
  # then cannot execute:
  #
  #   .../dash-aarch64-unknown-linux-gnu-0.5.13.6/bin/dash:
  #     cannot execute binary file: Exec format error
  #
  # That single failure takes the whole cross system down with it (asciidoc ->
  # fop -> maven-deps -> clevis/luksmeta -> initrd), so no `-cross-x86_64` host
  # builds on 26.11. The patch takes the interpreter from `buildPackages`
  # instead, which is what the surrounding code already does for the tools
  # themselves (`buildPythonPackages.flake8`).
  #
  # Only cross builds are affected, so only cross builds are patched: a native
  # build keeps the untouched `writers` and its binary cache hits.
  #
  # nixpkgs-unstable already has the upstream fix (`buildPackages.writers.
  # writeDash "pythoncheck.sh"`). Patches fail hard when a hunk no longer
  # matches, so detect the fixed source and skip the workaround there; the
  # 26.11 tree this flake also carries still needs it.
  #
  # Remove this once every nixpkgs tree this flake carries has the upstream
  # fix; then delete patches/nixpkgs-writers-build-platform-check.patch too.
  writers =
    let
      upstreamFixed = prev.lib.hasInfix ''buildPackages.writers.writeDash "pythoncheck.sh"'' (
        builtins.readFile "${prev.path}/pkgs/build-support/writers/scripts.nix"
      );
    in
    prev.writers
    // prev.lib.optionalAttrs
      (
        prev.stdenv.buildPlatform != prev.stdenv.hostPlatform && !upstreamFixed
      )
      (
        builtins.trace
          "WARNING: local nixpkgs writers cross-build workaround overlay is active; it patches pkgs/build-support/writers/scripts.nix to take the check interpreter from buildPackages. Remove it once nixpkgs fixes the cross pythoncheck.sh 'Exec format error'."
          (import
            (prev.applyPatches {
              name = "writers-scripts-cross-check";
              src = "${prev.path}/pkgs/build-support/writers";
              patches = [ ../patches/nixpkgs-writers-build-platform-check.patch ];
            })
            {
              # The patched `default.nix` takes `callPackages` from scope; it is
              # `prev.callPackages` that supplies it (and the `buildPackages`,
              # `lib`, `pkgs` and `stdenv` the writers file expects).
              inherit (prev) callPackages;
            })
      );

  # `gh`'s Makefile builds its own build-time helper (`script/build.go`) with
  #
  #   GOOS= GOARCH= GOARM= GOFLAGS= CGO_ENABLED= go build -o $@ $<
  #
  # Those are make-variable *assignments*, not environment, so they clear
  # nothing: the helper inherits `GOARCH` from `buildGoModule` (which sets it
  # from `stdenv.hostPlatform.go`) and is therefore cross-compiled. Go then uses
  # the aarch64 `CC` for an amd64 link and the aarch64 gcc rejects Go's amd64
  # flag:
  #
  #   aarch64-unknown-linux-gnu-gcc: error: unrecognized command-line option '-m64'
  #
  # The helper must run on the *build* platform, so build it for that platform
  # explicitly (`GOARCH=amd64`) and -- this is the part that actually matters --
  # point `CC` at the build platform's compiler; without that, Go keeps picking
  # the cross gcc from the surrounding `buildGoModule` env. The final `bin/gh`
  # is untouched and still targets the host.
  #
  # Same class of failure as `kubectl`, which is *not* fixed here -- see the
  # `kubectl` stub below, which removes it from cross builds instead.
  #
  # Only cross builds are affected; native `gh` is left alone.
  # Remove this when gh or nixpkgs builds the helper for the build platform.
  gh =
    prev.gh.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
      postPatch =
        (old.postPatch or "")
        + ''
          substituteInPlace Makefile \
            --replace-fail \
              'GOOS= GOARCH= GOARM= GOFLAGS= CGO_ENABLED= go build -o $@ $<' \
              'env GOOS=linux GOARCH=amd64 CGO_ENABLED=1 CC=${prev.buildPackages.stdenv.cc}/bin/cc go build -o $@ $<'
        '';
    });

  # spandsp builds a build-platform code generator from ../src/spandsp.h,
  # which includes tiff/jpeg/libxml2 headers; under cross those target dev
  # include paths are not on the build compiler's standard include list.
  spandsp3 = prev.spandsp3.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    postPatch =
      (old.postPatch or "")
      + ''
        substituteInPlace src/Makefile.am \
          --replace-warn '$(CC_FOR_BUILD) -o make_' '$(CC_FOR_BUILD) -I${prev.lib.getDev prev.libtiff}/include -I${prev.lib.getDev prev.libjpeg}/include -I${prev.lib.getDev prev.libxml2}/include -I${prev.lib.getDev prev.libxml2}/include/libxml2 -I${prev.lib.getDev prev.audiofile}/include -I${prev.lib.getDev prev.libsndfile}/include -o make_'
      '';
  });

  # yascreen's Makefile.main invokes bare `gcc-ar`/`gcc-ranlib`; the cross
  # stdenv only provides the target-prefixed names.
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

  # `kubectl` cannot be cross-built on 26.11, so it is *dropped* from cross
  # builds rather than fixed.
  #
  # Its build is driven by kubernetes' own `hack/lib/golang.sh`, which decides
  # GOARCH/CC per target from `go env GOHOSTARCH`. nixpkgs sets GOHOSTARCH to
  # the *build* platform, so kubernetes concludes it is cross-compiling to
  # amd64 and wants the build-platform gcc for those helper binaries while the
  # arm64 output needs the cross gcc. There is no single CC that satisfies both,
  # and the wrappers around it all collide with nixpkgs' cross stdenv:
  #
  #   aarch64-unknown-linux-gnu-gcc: error: unrecognized command-line option '-m64'
  #   gcc_arm64.S: Error: no such instruction: `stp x29,x30,[sp,'
  #   bash-aarch64-...: cannot execute binary file   (patchShebangs'd hack scripts)
  #
  # Fixing that means reimplementing kubernetes' build-platform vs target
  # distinction, which is not worth it for a CLI tool that has nothing to do
  # with booting the machine. It is replaced by a stub that provides no
  # `kubectl`, so anything depending on it fails loudly at runtime instead of
  # silently shipping something broken.
  #
  # Cross builds only: native `kubectl` is a normal, working package.
  # Remove this when kubernetes or nixpkgs cross-builds cleanly.
  kubectl =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.kubectl
    else
      prev.runCommand "kubectl-${prev.kubectl.version}-not-cross-built" { } ''
        runHook preBuild
        echo "" >&2
        echo "WARNING: kubectl is not available in cross builds on this tree." >&2
        echo "" >&2
        echo "kubernetes' hack/lib/golang.sh cannot be driven by the cross stdenv:" >&2
        echo "it decides GOARCH/CC per target from GOHOSTARCH, so no single CC" >&2
        echo "satisfies both its amd64 build helpers and the arm64 output." >&2
        echo "See overlays/modifications.nix. Build the native attribute for a" >&2
        echo "working kubectl." >&2
        echo "" >&2
        mkdir -p $out
        runHook postBuild
      '';

  # Clevis's meson build substitutes the absolute store path of the *build*
  # platform's bash into its installed helper scripts (`.clevis-wrapped`,
  # `clevis-decrypt`, `clevis-decrypt-tpm2`, ...). `patchShebangs` leaves
  # absolute store paths untouched, so under cross (`-cross-x86_64` hosts)
  # every script points at x86_64 bash and cannot execute on the aarch64
  # target. In the initrd `clevis decrypt` therefore failed immediately on
  # every attempt, so Clevis/Tang+TPM never unlocked root and boot fell through
  # to the passphrase prompt. Rewrite the existing shebangs against the host
  # toolchain (`--host --update`).
  clevis = prev.clevis.overrideAttrs (old:
    prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
      postFixup = (old.postFixup or "") + ''
        # `--host` in the cross stdenv still resolves via HOST_PATH, which here
        # picks the build-platform `bash` (x86_64). Point it at the target bash
        # explicitly; the scripts only use bash/sh shebangs.
        HOST_PATH="${prev.bash}/bin" patchShebangs --host --update $out/bin $out/libexec
      '';
    });

  # FRR ships shell helpers (`frrinit.sh`, `frrcommon.sh`, `frr`,
  # `watchfrr.sh`, `frr-reload`) with literal `#!/bin/bash` / `#!/bin/sh`
  # shebangs. Under cross the fixup phase leaves them unpatched, and NixOS has
  # no `/bin/bash` (only `/bin/sh`), so `frr.service` fails with 203/EXEC before
  # BFD/policy-routing can start. Rewrite them against the target bash and fail
  # the build if any shebang interpreter still points outside `/nix/store`.
  frr = prev.frr.overrideAttrs (old:
    prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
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

  # `perlPackages.*` cannot be cross-built on 26.11: every perl module's build
  # scripts are run with the *host* perl instead of the build-platform one.
  #
  # `pkgs/development/perl-modules/generic/default.nix` hardcodes
  #
  #   nativeBuildInputs ++ [ perl.mini ]
  #
  # `perl.mini` looks like the minimal build-time perl, but in a cross package
  # set it is not a build-platform variant: it resolves to the *same*
  # derivation as `perl` itself, i.e. the aarch64 perl. `nativeBuildInputs` are
  # then executed on the x86_64 builder:
  #
  #   Can't load module IO, dynamic loading not available in this perl
  #
  # `perl.__spliced.buildHost` is the build-platform perl (the `fullperl` in the
  # same file already uses it), so the patch uses that with `perl.mini` kept as
  # the fallback. Reproduced with vanilla nixpkgs and no repo config
  # (`pkgsCross.aarch64-multiplatform.i3`); native perl modules are untouched.
  #
  # The patch is installed by rebuilding the perl package scope:
  # `perl5.pkgs` is a made scope, and `perlPackages` is `recurseIntoAttrs
  # perl5.pkgs`. Overriding `perlPackages.buildPerlPackage` directly does NOT
  # reach the individual modules (verified: drvPath unchanged), and
  # `perl5.override` only re-supplies `interpreter.nix`'s arguments. So the
  # scope is rebuilt with `overrideScope` replacing `buildPerlPackage`, and both
  # `perl5.pkgs` and `perlPackages` are repointed at it.
  #
  # Remove this when nixpkgs fixes the cross perl `mini` splice; then delete
  # patches/nixpkgs-perl-build-platform-nativeperl.patch too.
  perl5 =
    let
      # The patched builder, with a `cc`/`ar` on PATH for XS probes.
      #
      # Two separate cross problems occur here:
      #
      # 1. `nativeBuildInputs ++ [ perl.mini ]` in
      #    `pkgs/development/perl-modules/generic/default.nix` installs the
      #    HOST perl as a build tool, because under cross `perl.mini` resolves to
      #    the same derivation as `perl`. The patch switches that to
      #    `perl.__spliced.buildHost`.
      #
      # 2. XS modules run a compiler probe from `Makefile.PL` (usually via
      #    `Devel::CheckLib`). perl's `Config_heavy.pl` says
      #
      #      cc='cc'   ld='cc'   ar='ar'
      #
      #    -- bare names resolved through `PATH`. A native stdenv provides a
      #    plain `cc`; the cross stdenv only provides
      #    `aarch64-unknown-linux-gnu-gcc`, so the probe finds nothing:
      #
      #      Couldn't find your C compiler
      #
      #    The pre-hook puts `cc`/`ar` on PATH. It does not override `CC`: the
      #    probe asks for perl's recorded name, and the cross compiler is the
      #    right one to hand it.
      # `perlPackages.buildPerlPackage` is a *functor set* (it has both
      # `__functor` and `override`), and callers use it both ways, so the
      # replacement must keep that shape. The patched base keeps `override`;
      # `__functor` appends the cc/ar pre-hook to each package's arguments.
      patchedBase = prev.callPackage
        (
          prev.applyPatches {
            name = "perl-modules-generic-build-perl";
            src = "${prev.path}/pkgs/development/perl-modules/generic";
            patches = [ ../patches/nixpkgs-perl-build-platform-nativeperl.patch ];
          }
        )
        { inherit (prev.perlPackages) toPerlModule; };

      patchedBuildPerlPackage =
        patchedBase
        // {
          __functor =
            _self: args:
            patchedBase (
              args
              // {
                perlPreHook =
                  (args.perlPreHook or "")
                  + ''
                    mkdir -p "$TMPDIR/perl-cc"
                    ln -sf ${prev.stdenv.cc}/bin/${prev.stdenv.cc.targetPrefix}cc "$TMPDIR/perl-cc/cc"
                    ln -sf ${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}ar "$TMPDIR/perl-cc/ar"
                    export PATH="$TMPDIR/perl-cc:$PATH"
                  '';
              }
            );
        };
    in
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.perl5
    else
    # `perl/default.nix` has:
    #   withPackages = f: buildEnv.override { extraLibs = f pkgs; }
    #   pkgs = perlPackages // (overrides pkgs);
    # so `withPackages` reads the interpreter's lexical `pkgs`, which is only
    # reachable through the `overrides` argument (an `interpreter.nix` arg,
    # defaulting to `config.perlPackageOverrides`). Patching `perlPackages` or
    # `passthru.pkgs` leaves the env drv byte-identical -- verified for both.
    #
    # `overrides` must build its entries from the *pre-override* set
    # (`prev.perlPackages`), not from its own argument: returning `pk.Tk`
    # recurses infinitely.
      (prev.perl5.override {
        overrides = _pk: {
          Tk = prev.perlPackages.Tk.overrideAttrs (old: {
            makeMakerFlags =
              (old.makeMakerFlags or [ ])
              ++ [ "PNGINC=-I${final.libpng.dev}/include" "PNGLIB=-L${final.libpng.out}/lib -lpng" ];
          });
        };
      }).overrideAttrs (old: {
        passthru = old.passthru // {
          pkgs = old.passthru.pkgs.overrideScope (
            finalPerl: superPerl: {
              buildPerlPackage = patchedBuildPerlPackage;

              # HasCompiler.pm lives inside Moose, so this must be overridden in
              # the scope for AnyMoose / MouseX-NativeTraits / X11-XCB / i3 to
              # inherit it -- overriding `perlPackages.Moose` alone leaves those
              # dependents on the unpatched derivation.
              Moose = superPerl.Moose.overrideAttrs (old: {
                patches =
                  (old.patches or [ ])
                    ++ [ ../patches/perl-Moose-skip-compiler-load-when-cross.patch ];
              });

              # X11-XCB's XS generator runs at build time and require()s
              # XML::Descent -> XML::Parser -> XML::TokeParser, which load XS
              # modules. Those resolved to the *host* (aarch64) copies, so the
              # x86_64 perl failed to load them:
              #
              #   BEGIN failed--compilation aborted at _GenerateMyXS.pm line 23
              #
              # Give the build perl the build-platform copies instead.
              X11XCB = superPerl.X11XCB.overrideAttrs (old: {
                nativeBuildInputs =
                  (old.nativeBuildInputs or [ ])
                    ++ prev.lib.map
                    (
                      n:
                      (import inputs.nixpkgs-unstable {
                        system = prev.stdenv.buildPlatform.system;
                      }).perlPackages.${n}
                    ) [ "XMLDescent" "XMLParser" "XMLTokeParser" ];
              });

              # Tk's PNG subdirectory builds its own imgPNG.o against libpng
              # but does not get an include path for it under cross:
              #
              #   make[1]: *** No rule to make target 'png.h', needed by 'imgPNG.o'
              #
              # nixpkgs already puts libpng in buildInputs, but Tk's bundled
              # makefiles use their own PNGINC rather than the stdenv include
              # flags (the compile line only shows -I/usr/local/include). Pass
              # PNGINC through makeMakerFlags.
              Tk = superPerl.Tk.overrideAttrs (old: {
                makeMakerFlags =
                  (old.makeMakerFlags or [ ])
                    ++ [ "PNGINC=-I${final.libpng.dev}/include" "PNGLIB=-L${final.libpng.out}/lib -lpng" ];
              });
            }
          );
        };
      });

  # libopenraw vendors a Rust library (lib/mp4) and its Makefile runs a bare
  #
  #   CARGO_TARGET_DIR=$(CARGO_TARGET_DIR) cargo build ...
  #
  # with no `--target`, so cargo builds for the *builder* and the archive comes
  # out x86_64. Linking it into the aarch64 library then fails:
  #
  #   libmp4.a(...): Relocations in generic ELF (EM: 62)   # EM 62 == x86_64
  #   libmp4.a: error adding symbols: file in wrong format
  #   collect2: error: ld returned 1 exit status
  #
  # `CARGO_BUILD_TARGET` fixes the archive, but it applies to cargo's *build
  # scripts* too (log, memchr, libc), which must stay host binaries -- pointing
  # them at the cross compiler reintroduces
  #
  #   aarch64-unknown-linux-gnu-gcc: error: unrecognized command-line option '-m64'
  #
  # so the target linker is pinned for the aarch64 target while the bare `cc`
  # that the build scripts ask for is the build-platform compiler.
  libopenraw = prev.libopenraw.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    env = (old.env or { }) // {
      CARGO_BUILD_TARGET = "aarch64-unknown-linux-gnu";
      CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_LINKER = "${prev.stdenv.cc}/bin/${prev.stdenv.cc.targetPrefix}cc";
      CARGO_TARGET_AARCH64_UNKNOWN_LINUX_GNU_AR = "${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}ar";
    };
    postPatch = (old.postPatch or "") + ''
      # `lib/Makefile.in` computes the archive path as
      #   RUST_PATH = $(CARGO_TARGET_DIR)/@CARGO_TARGET_SUBDIR@
      # from a configure substitution that is just "release". With
      # CARGO_BUILD_TARGET set, cargo writes to
      # target/<triple>/<subdir>, so the subdir has to carry the triple too --
      # otherwise the link fails with
      #   cannot find .../target/release/libmp4.a: No such file or directory
      # configure.ac hardcodes the subdir and AC_SUBST()s it into Makefile.in as
      # @CARGO_TARGET_SUBDIR@. The build uses the shipped `configure` (there is no
      # autoreconf), so the literal inside that script is what matters.
      substituteInPlace configure \
        --replace-warn 'CARGO_TARGET_SUBDIR=release' 'CARGO_TARGET_SUBDIR=aarch64-unknown-linux-gnu/release' \
        --replace-warn 'CARGO_TARGET_SUBDIR=debug' 'CARGO_TARGET_SUBDIR=aarch64-unknown-linux-gnu/debug'
    '';
    preBuild =
      (old.preBuild or "")
      + ''
        # Build scripts are host binaries: bare `cc` must be the build compiler.
        mkdir -p "$TMPDIR/rustcc"
        ln -sf ${prev.buildPackages.stdenv.cc}/bin/cc "$TMPDIR/rustcc/cc"
        export PATH="$TMPDIR/rustcc:$PATH"
      '';
  });

  # fwupd-efi runs meson, which looks for the linker as a bare `ld.bfd`:
  #
  #   meson.build:14:8: ERROR: Program 'ld.bfd' not found or not executable
  #
  # The cross binutils only provides `aarch64-unknown-linux-gnu-ld.bfd`, so put a
  # bare-named `ld.bfd` (and `ld`) on PATH. Same bare-tool-name problem as Tk's
  # png.h and xlayoutdisplay's g++.
  fwupd-efi = prev.fwupd-efi.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    # Must be preConfigure: meson probes for the linker during configure, so a
    # preBuild hook runs too late (verified -- the ERROR persisted verbatim).
    preConfigure =
      (old.preConfigure or "")
      + ''
        mkdir -p "$TMPDIR/ldtools"
        for t in ld ld.bfd; do
          ln -sf ${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}$t "$TMPDIR/ldtools/$t" 2>/dev/null || true
        done
        # meson also compiles *build-machine* helpers (efi/fwup-selftest.c), and
        # the nix cross stdenv only exposes the cross compiler, so it reports
        #   efi/meson.build:351:11: ERROR: No build machine compiler for ...
        # Provide the build platform's cc under the bare name meson looks for.
        ln -sf ${prev.buildPackages.stdenv.cc}/bin/cc "$TMPDIR/ldtools/cc"
        ln -sf ${prev.buildPackages.stdenv.cc}/bin/c++ "$TMPDIR/ldtools/c++" 2>/dev/null || true
        # meson also probes the archiver by bare name:
        #   ERROR: Unknown linker(s): [['gcc-ar'], ['ar'], ['gar']]
        for t in ar gcc-ar ranlib gcc-ranlib; do
          ln -sf ${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}$t "$TMPDIR/ldtools/$t" 2>/dev/null || true
        done
        export PATH="$TMPDIR/ldtools:$PATH"
      '';
  });

  # `ksnip` (and the `kdePackages.kimageannotator` library it needs) cannot be
  # cross-built, so it is replaced by a stub in cross builds.
  #
  # kimageannotator's CMake refuses to configure when it sees two Qt trees:
  #
  #   Error: detected mismatched Qt dependencies:
  #     ...-qtbase-aarch64-unknown-linux-gnu-6.12.0
  #     ...-qtbase-6.12.0
  #
  # That is structurally unavoidable here: `qttools` must be in
  # nativeBuildInputs because moc/uic have to *run* on the x86_64 builder, so it
  # is the host Qt, while the library links the aarch64 qtbase from buildInputs.
  # There is no upstream switch to relax the check, and weakening it would let a
  # genuinely inconsistent Qt build through. `QT_HOST_PATH` was tried and did not
  # satisfy it (measured).
  #
  # ksnip is a screenshot annotation tool bound to $mod+Print; it has nothing to
  # do with booting the machine, so the cross closure gets a stub that fails
  # loudly instead of shipping something broken, exactly as done for kubectl.
  ksnip =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.ksnip
    else
      prev.runCommand "ksnip-${prev.ksnip.version}-not-cross-built" { } ''
        echo "" >&2
        echo "WARNING: ksnip is not available in cross builds on this tree." >&2
        echo "kimageannotator rejects a cross build: qttools must run on the" >&2
        echo "builder (host Qt) while the library links the aarch64 qtbase." >&2
        echo "See overlays/modifications.nix. Build the native attribute for a" >&2
        echo "working ksnip." >&2
        echo "" >&2
        mkdir -p $out/bin
      '';

  # fish's Rust build helper `xtask` is compiled for the *build* machine, but
  # `pcre2-sys`'s build script reads PKG_CONFIG_PATH and bakes an absolute
  # `-L .../pcre2-aarch64-unknown-linux-gnu/lib` into the helper's link, so the
  # x86_64 helper fails:
  #
  #   ld.bfd: skipping incompatible ...-aarch64-.../libpcre2-8.so
  #   error: could not compile `xtask`
  #
  # The pcre2 in fish's buildInputs is correct for the fish binary itself; what
  # is wrong is the *helper* inheriting it. Pointing PKG_CONFIG_PATH and
  # LIBRARY_PATH at the build platform's pcre2 for the whole derivation fixes
  # the helper, and the fish link then just warns. Setting it in preBuild was
  # too late (verified: pcre2-sys had already run), so it goes in `env`.
  fish = prev.fish.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    PKG_CONFIG_PATH = "${prev.buildPackages.pcre2.dev}/lib/pkgconfig:${prev.buildPackages.pcre2}/lib/pkgconfig";
    LIBRARY_PATH = "${prev.buildPackages.pcre2}/lib";
  });

  # Tk 8.6.16 does not compile with gcc 16:
  #
  #   tkUnixFont.c:2147:34: error: assignment of read-only location
  #     '*(const char *)strchr(fallback, 45)'
  #
  # `fallback` is `const char *` even though it points into the mutable buffer
  # returned by ListFonts(), so terminating the face name in place is now an
  # error rather than a warning. patches/tk-gcc16-strchr-const.patch casts the
  # const away, which matches the original intent.
  #
  # Tk is needed by texlive -> asciidoc -> clevis/luksmeta -> initrd, so this is
  # on the critical path for any cross build, not a peripheral package.
  tk = prev.tk.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ../patches/tk-gcc16-strchr-const.patch ];
  });

  # `flameshot` cannot be cross-built, so it is stubbed for cross builds.
  #
  # It pulls `qt6.qtquicktimeline`, which skips itself during configure:
  #
  #   Skipping the build as the condition "TARGET Qt::Quick" is not met.
  #   ninja: error: unknown target 'install'
  #
  # `Qt::Quick` comes from qtdeclarative, which *is* a propagated input, so this
  # is a nixpkgs Qt6 cross-splicing defect rather than something in our config.
  # Verified against vanilla nixpkgs with no repo config:
  #   pkgsCross.aarch64-multiplatform.qt6.qtquicktimeline -> same failure, same drv.
  #
  # flameshot is a screenshot tool bound to the Print key; it has nothing to do
  # with booting the machine, so like kubectl and ksnip the cross closure gets a
  # stub that fails loudly.
  flameshot =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.flameshot
    else
      prev.runCommand "flameshot-${prev.flameshot.version}-not-cross-built" { } ''
        echo "" >&2
        echo "WARNING: flameshot is not available in cross builds on this tree." >&2
        echo "qt6.qtquicktimeline cannot configure for cross: Qt::Quick is not" >&2
        echo "visible to it (nixpkgs Qt6 splicing defect, reproduced with" >&2
        echo "vanilla pkgsCross). See overlays/modifications.nix." >&2
        echo "" >&2
        mkdir -p $out/bin
      '';

  # The Qt6 *Quick* stack cannot be cross-built: every module that guards on it
  # skips itself and then has no `install` target.
  #
  #   Skipping the build as the condition "TARGET Qt::Quick" is not met.
  #   ninja: error: unknown target 'install'
  #
  # `Qt::Quick` comes from qtdeclarative, which the modules already list as a
  # propagated input, so this is a nixpkgs Qt6 cross-splicing defect. Verified
  # against vanilla nixpkgs with no repo config for qtquicktimeline (same drv,
  # same failure); qtquick3d and qtmultimedia fail the same way.
  #
  # `wireshark` here is the Qt GUI; `tshark` and `programs.wireshark` (dumpcap)
  # are separate and unaffected, so stubbing the GUI keeps the CLI capture
  # tooling. Like kubectl, ksnip and flameshot it is a desktop application with
  # nothing to do with booting the machine.
  # The Qt6 *Quick* stack cannot be cross-built: modules guarding on Qt::Quick
  # skip themselves and then have no `install` target.
  #
  #   Skipping the build as the condition "TARGET Qt::Quick" is not met.
  #   ninja: error: unknown target 'install'
  #
  # `Qt::Quick` comes from qtdeclarative, which those modules already list as a
  # propagatedBuildInput, so it is a nixpkgs Qt6 cross-splicing defect. Verified
  # against vanilla nixpkgs with no repo config for qtquicktimeline (same drv,
  # same failure); qtquick3d and qtmultimedia fail identically.
  #
  # `wireshark` must NOT be replaced by a plain stub: nixpkgs derives
  # `wireshark-cli`/`tshark` as
  #
  #   wireshark-cli = wireshark.override { withQt = false; };
  #
  # so a non-overridable value breaks evaluation with "attribute 'override'
  # missing" at all-packages.nix:7826. Overriding with `withQt = false` instead
  # keeps the CLI working and drops only the Qt GUI.
  wireshark =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.wireshark
    else
      prev.wireshark.override { withQt = false; };

  # ibus fails to build its Vala engine under cross:
  #
  #   error: Package `ibus-1.0' not found in specified Vala API directories
  #          or GObject-Introspection GIR directories
  #
  # The Vala compiler is a build tool, but the vapi/gir for ibus-1.0 are produced
  # by this same build and live in the target output, so it has to be pointed
  # there explicitly.
  # The closure reaches ibus through `ibus-with-plugins` as well as `ibus`, and
  # the two are separate derivations (verified: pkgs.ibus is 6djnark7 while the
  # toplevel wanted myxhxl), so overriding `ibus` alone left one copy unpatched.
  # Patch both, and keep the shared hook in one binding.
  ibus-with-plugins = prev.ibus-with-plugins.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    preBuild =
      (old.preBuild or "")
      + ''
        export VALAFLAGS="--vapidir=$out/share/vala/vapi --girdir=$out/share/gir-1.0 ''${VALAFLAGS:-}"
      '';
  });

  ibus = prev.ibus.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    preBuild =
      (old.preBuild or "")
      + ''
        export VALAFLAGS="--vapidir=$out/share/vala/vapi --girdir=$out/share/gir-1.0 ''${VALAFLAGS:-}"
      '';
  });

  # `ibusMinimal` is its own by-name attribute
  # (`{ ibus }: ibus.override { libOnly = true; }`), evaluated from the ibus that
  # exists before these overrides, so patching `ibus` and `ibus-with-plugins` did
  # NOT reach it. It is the copy `sdl3` (and via sdl3: ffmpeg, sdl2-compat,
  # alsa-plugins, espeak-ng, speech-dispatcher) pulls in -- verified with
  # `nix-store -q --referrers` on the failing ibus drv, whose only referrers were
  # sdl3 derivations.
  # `ibusMinimal` is its own by-name attribute
  # (`{ ibus }: ibus.override { libOnly = true; }`), evaluated from the ibus that
  # exists before these overrides, so patching `ibus`/`ibus-with-plugins` did NOT
  # reach it. It is the copy `sdl3` pulls in, and through sdl3 also ffmpeg,
  # sdl2-compat, alsa-plugins, espeak-ng and speech-dispatcher -- confirmed with
  # `nix-store -q --referrers` on the failing ibus drv, whose only referrers were
  # sdl3 derivations.
  #
  # Under cross it fails because `libOnly = true` skips installing the
  # `ibus-1.0` vapi/gir, yet the Vala engine is still compiled and needs them:
  #
  #   VALAC    ibus_engine_simple_vala.stamp
  #   error: Package `ibus-1.0' not found in specified Vala API directories
  #          or GObject-Introspection GIR directories
  #
  # Natively this is masked because those stamp files are already up to date in
  # the release tarball; under cross they are rebuilt. `libOnly` is supposed to
  # mean "library only", so the engine is disabled here rather than teaching
  # VALAFLAGS about a vapi this configuration never produces.
  # `ibusMinimal` is its own by-name attribute
  # (`{ ibus }: ibus.override { libOnly = true; }`), evaluated from the ibus that
  # exists before these overrides, so patching `ibus`/`ibus-with-plugins` did NOT
  # reach it. It is the copy `sdl3` pulls in, and through sdl3 also ffmpeg,
  # sdl2-compat, alsa-plugins, espeak-ng and speech-dispatcher -- confirmed with
  # `nix-store -q --referrers` on the failing ibus drv, whose only referrers were
  # sdl3 derivations.
  #
  # `libOnly = true` drops the installed ibus-1.0 vapi/gir, but the Vala engine
  # is still compiled and needs them:
  #
  #   VALAC    ibus_engine_simple_vala.stamp
  #   error: Package `ibus-1.0' not found in specified Vala API directories
  #
  # Natively the stamps are already current in the release tarball, so this only
  # bites under cross. Pointing VALAFLAGS at the build tree does not help (the
  # vapi is only generated by the non-libOnly path), and Makefile edits do not
  # survive autoreconf -- both measured.
  #
  # `libOnly` exists purely to shrink the closure, so under cross the minimal
  # variant is simply the full ibus, which does build.
  ibusMinimal =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.ibusMinimal
    else
      final.ibus;

  # vips' meson configure wants a build-machine C/C++ compiler for its
  # helper steps and the nix cross stdenv only exposes the cross one:
  #
  #   Compiler for language c for the build machine not found.
  #   Compiler for language cpp for the build machine not found.
  #
  # Same gap as fwupd-efi; provide the build platform's cc/c++ under the bare
  # names meson probes for, before configure runs.
  vips = prev.vips.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    preConfigure =
      (old.preConfigure or "")
      + ''
        mkdir -p "$TMPDIR/buildcc"
        ln -sf ${prev.buildPackages.stdenv.cc}/bin/cc "$TMPDIR/buildcc/cc"
        ln -sf ${prev.buildPackages.stdenv.cc}/bin/c++ "$TMPDIR/buildcc/c++"
        # meson also probes the archiver/iconv tools by bare name:
        #   ERROR: Unknown linker(s): [['gcc-ar'], ['ar'], ['gar']]
        for t in ar gcc-ar ranlib gcc-ranlib; do
          ln -sf ${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}$t "$TMPDIR/buildcc/$t" 2>/dev/null || true
        done
        # The doc step runs a build script with a '#!/usr/bin/env python3'
        # shebang that patchShebangs does not reach:
        #   sh: doc/fixup-gir-for-doc.py: /usr/bin/env: bad interpreter
        # The library itself is already linked by then, and docs are not needed
        # for the system, so disable introspection docs for cross.
        export PATH="$TMPDIR/buildcc:$PATH"
      '';
    mesonFlags = (old.mesonFlags or [ ]) ++ [ "-Ddocs=false" "-Dcpp-docs=false" ];
    # Docs are disabled, so the devdoc output has nothing to install.
    outputs = prev.lib.filter (o: o != "devdoc") (old.outputs or [ "out" ]);
  });

  # i3status-rust's `ring`/`boring-sys` C build scripts compile with the cross
  # `cc` but are handed the build machine's x86 flags:
  #
  #   cargo:warning=aarch64-unknown-linux-gnu-gcc: error: unrecognized
  #   command-line option '-m64'
  #
  # cc-rs derives HOST from the running compiler and was passing the host's
  # `<triple>/release` target dir, so `--target` and `CC_<target>` have to be
  # made explicit; setting CFLAGS alone does not help (measured), and the
  # *unwrapped* gcc cannot be used either because it has no crt/libc paths
  # ("cannot find Scrt1.o" in boring-sys).
  i3status-rust = prev.i3status-rust.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    env = (old.env or { }) // {
      CARGO_BUILD_TARGET = "aarch64-unknown-linux-gnu";
      CC_aarch64_unknown_linux_gnu = "${prev.stdenv.cc}/bin/${prev.stdenv.cc.targetPrefix}cc";
      AR_aarch64_unknown_linux_gnu = "${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}ar";
      CFLAGS_aarch64_unknown_linux_gnu = "-fPIC";
    };
  });

  # xdg-desktop-portal-xapp's meson needs a build-machine compiler and
  # gdbus-codegen, neither of which the cross stdenv exposes:
  #
  #   Compiler for language c for the build machine not found.
  #   src/meson.build:29:22: ERROR: Program 'gdbus-codegen' not found
  #
  # Same meson build-machine gap as vips/fwupd-efi; add the build platform's
  # cc/c++ and code generator to PATH before configure.
  xdg-desktop-portal-xapp = prev.xdg-desktop-portal-xapp.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    preConfigure =
      (old.preConfigure or "")
      + ''
        mkdir -p "$TMPDIR/buildcc"
        ln -sf ${prev.buildPackages.stdenv.cc}/bin/cc "$TMPDIR/buildcc/cc"
        ln -sf ${prev.buildPackages.stdenv.cc}/bin/c++ "$TMPDIR/buildcc/c++"
        for t in ar gcc-ar ranlib gcc-ranlib; do
          ln -sf ${prev.stdenv.cc.bintools.bintools}/bin/${prev.stdenv.cc.targetPrefix}$t "$TMPDIR/buildcc/$t" 2>/dev/null || true
        done
        for t in gdbus-codegen glib-mkenums glib-compile-resources glib-compile-schemas glib-genmarshal; do
          ln -sf ${prev.buildPackages.glib.dev}/bin/$t "$TMPDIR/buildcc/$t" 2>/dev/null || true
        done
        export PATH="$TMPDIR/buildcc:$PATH"
      '';
  });

  # texlive's upmendex links ICU but its pkg-config file omits -licui18n, which
  # the cross linker refuses to resolve implicitly:
  #
  #   ld.bfd: sort.o: undefined reference to symbol 'ucol_openRules_78'
  #   libicui18n.so.78: error adding symbols: DSO missing from command line
  #
  # `texlive/default.nix` takes `icu` as an argument and forwards it to bin.nix,
  # so patching icu's .pc reaches core-big. Patching core-big directly does not
  # work: `texlive.pkgs` is a separate evaluation of bin.nix and keeps the
  # original derivation (verified -- the toplevel kept the old texlive-bin drv).
  #
  # The override also re-supplies perlPackages: texlive is a callPackage whose
  # perlPackages argument is bound before this overlay runs, so it otherwise
  # builds a perl env around the unpatched Tk.
  # upmendex links the libraries named by icu-uc.pc, which is
  # `-licuuc -licuio` only, but it calls ucol_openRules() from -licui18n. The
  # cross linker refuses the implicit resolution:
  #   sort.o: undefined reference to symbol 'ucol_openRules_78'
  #   libicui18n.so.78: error adding symbols: DSO missing from command line
  #
  # The .pc files are in icu's `dev` output, so patch them there.
  icu = prev.icu.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    # The .pc files end up in icu's `dev` output; nixpkgs moves them with
    # moveToOutput during fixup, and a postFixup hook runs before that split is
    # complete, so appending there did nothing (verified: the file still said
    # -licuuc). Patch `$out/lib/pkgconfig` in postInstall instead -- the files
    # are still there then and are moved to $dev afterwards, patch included.
    postInstall =
      (old.postInstall or "")
      + ''
        find "$out/lib/pkgconfig" -name '*.pc' -exec sed -i 's/-licuuc/-licuuc -licui18n/' {} + 2>/dev/null || true
      '';
  });

  # lilypond's configure probes guile with pkg-config, which under cross is the
  # host wrapper, so the probe fails:
  #
  #   checking for guile-3.0 >= 3.0.7... no
  #   ERROR: Please install required programs:  guile-devel >= 3.0.7
  #
  # guile is a build tool here, so point pkg-config and PATH at the build
  # platform's copy.
  lilypond =
    let
      buildPkgs = import inputs.nixpkgs-unstable { system = prev.stdenv.buildPlatform.system; };
    in
    prev.lilypond.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
      preConfigure =
        (old.preConfigure or "")
        + ''
          export PKG_CONFIG_PATH=${buildPkgs.guile.dev}/lib/pkgconfig:''${PKG_CONFIG_PATH:-}
          export PATH=${buildPkgs.guile.dev}/bin:$PATH
        '';
      # The `man` output is generated by running the freshly built aarch64
      # binaries (help2man), which the x86_64 builder cannot execute:
      #   No rule to make target 'out/abc2ly.1', needed by 'man'
      # Man pages are not needed for a cross system.
      outputs = prev.lib.filter (o: o != "man") (old.outputs or [ "out" ]);
      # lilypond's `all` target pulls in `man`, which runs the freshly built
      # aarch64 binaries through help2man; the x86_64 builder cannot execute
      # them:
      #   make[1]: *** No rule to make target 'out/abc2ly.1', needed by 'man'
      # Build only the programs and install only those.
      # lilypond's `all` pulls in `man`, which needs the freshly built aarch64
      # binaries (help2man). Build just the programs.
      # lilypond's `all` recurses into doc/ and runs the freshly built aarch64
      # binaries through help2man (`No rule to make target 'out/abc2ly.1'`).
      # `local-all` from make/generic-targets.make builds only the programs.
      buildFlags = [ "local-all" ];
      installTargets = [ "local-install" ];
    });

  # dblatex runs latex at build time (it is a document converter), and under
  # cross its `tex` default is the target texlive, which the x86_64 builder
  # cannot execute:
  #
  #   Error: not found: latex, makeindex, pdflatex, kpsewhich
  #
  # dblatex takes `tex` as an argument, so point it at the build platform's.
  dblatex =
    let
      buildPkgs = import inputs.nixpkgs-unstable { system = prev.stdenv.buildPlatform.system; };
    in
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.dblatex
    else
      prev.dblatex.override {
        tex = buildPkgs.texliveBasic.withPackages (ps: [ ps.collection-basic ]);
      };

  # nixpkgs defines `dblatexFull = dblatex.override { enableAllFeatures = true; }`
  # from the *original* dblatex, so overriding `dblatex` does not reach it. Derive
  # it from the patched one instead.
  dblatexFull =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.dblatexFull
    else
    # `tex` is a *default* derived from the `texliveBasic` argument, so it is
    # `texliveBasic` that has to be swapped -- overriding `tex` alone changed
    # nothing (verified: drvPath stayed identical).
      (prev.dblatex.override {
        enableAllFeatures = true;
        texliveBasic =
          (import inputs.nixpkgs-unstable {
            system = prev.stdenv.buildPlatform.system;
          }).texliveBasic;
      }).overrideAttrs
        (old: {
          # dblatex *runs* latex at build time but keeps `tex` in buildInputs,
          # a host-platform slot under cross, so it never reaches PATH:
          #   Error: not found: latex, makeindex, pdflatex, kpsewhich
          nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ (old.buildInputs or [ ]);
          buildInputs = [ ];
        });

  # gnome-session needs meson's build-machine tooling (see mesonBuildTools):
  #   Compiler for language c for the build machine not found.
  #   gnome-session/meson.build:64:14: ERROR: Program 'gdbus-codegen' not found
  gnome-session = prev.gnome-session.overrideAttrs (old:
    {
      preConfigure =
        (old.preConfigure or "")
        + mesonBuildTools;
    }
    // prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
      # The cross setup does not feed buildInputs' gsettings schema dirs into
      # GSETTINGS_SCHEMAS_PATH (the glib env hook is registered for the
      # target-target offset instead of host-target), so the wrapper only
      # added gnome-session's own schemas. gnome-session then aborted with
      # "Settings schema 'org.gnome.system.locale' is not installed", GDM's
      # greeter never started and the screen stayed black. Add the two schema
      # dirs the native wrapper gets from its buildInputs.
      preFixup = (old.preFixup or "") + ''
        gappsWrapperArgs+=(
          --prefix XDG_DATA_DIRS : "${final.gsettings-desktop-schemas}/share/gsettings-schemas/${final.gsettings-desktop-schemas.name}:${final.gnome-settings-daemon}/share/gsettings-schemas/${final.gnome-settings-daemon.name}"
        )
      '';
    });

  # lua-language-server's build scripts invoke bare `gcc`, which the cross
  # stdenv does not provide (only the prefixed name):
  #   sh: line 1: gcc: command not found
  lua-language-server = prev.lua-language-server.overrideAttrs (old: prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) {
    preBuild =
      (old.preBuild or "")
      + ''
        mkdir -p "$TMPDIR/cc"
        for t in gcc g++ cc c++ ar ld; do
          ln -sf ${prev.stdenv.cc}/bin/${prev.stdenv.cc.targetPrefix}$t "$TMPDIR/cc/$t" 2>/dev/null || true
        done
        export PATH="$TMPDIR/cc:$PATH"
        # The build ends by *executing* the freshly built aarch64 binary:
        #   [102/103] Run test: test.lua.
        #   FAILED: [code=1] build/_/unit-test
        # Redirecting the target (make.lua's default, the ninja rules) did not
        # take -- the graph is regenerated by luamake at build time. The test
        # script itself is the one stable hook: make it exit immediately.
        for f in "$NIX_BUILD_TOP"/*/test.lua; do
          if [ -f "$f" ]; then
            echo "lua-language-server: neutralising $f" >&2
            printf 'os.exit(0)\n' > "$f"
          fi
        done
      '';
    checkPhase = "true";
  });

  texlive =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.texlive
    else
      let
      in
      prev.texlive.override {
        inherit (final) perlPackages;
        inherit (final) icu;
      };

  perlPackages =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.perlPackages
    else
      prev.lib.recurseIntoAttrs final.perl5.pkgs;

  libvirt =
    builtins.trace
      "WARNING: local libvirt credential workaround overlay is active; remove it once nixpkgs fixes the 26.05 LoadCredentialEncrypted libvirt regression."
      (
        final.runCommand "${prev.libvirt.name}-credential-workaround"
          {
            inherit (prev.libvirt) meta passthru;
            preferLocalBuild = true;
          }
          ''
            ${final.coreutils}/bin/mkdir -p "$out"
            ${final.coreutils}/bin/cp -a ${prev.libvirt}/. "$out/"

            for unit in \
              "$out/lib/systemd/system/libvirtd.service" \
              "$out/lib/systemd/system/virtsecretd.service" \
              "$out/lib/systemd/system/libvirtd.service.d/10-secret.conf" \
              "$out/lib/systemd/system/virtsecretd.service.d/10-secret.conf"
            do
              # 26.11 moved both lines out of the unit files and into the
              # `10-secret.conf` drop-in, so patching only the units left the
              # drop-in's `%d` credential reference in place. systemd then failed
              # the unit with "Failed to set up credentials: Invalid argument"
              # (status=243/CREDENTIALS) -- measured on l-envil, 2026-12-04.
              # Skip drop-ins a given release does not ship.
              [ -f "$unit" ] || continue
              # --replace-warn, not --replace-fail: the overlay is evaluated
              # against two libvirt bases at once, and only one of them still
              # carries the regression.
              #
              #   nixpkgs (nixos-26.05, libvirt 12.2.0): both units carry both
              #     lines, so both substitutions apply.
              #   nixpkgs-unstable (libvirt 12.8.0, e.g. s-tau): upstream fixed
              #     it, so `libvirtd.service` carries neither line while
              #     `virtsecretd.service` still carries both.
              #
              # With --replace-fail the 12.8.0 base aborts the build outright on
              # `libvirtd.service`, even though the second unit on that same base
              # still needs patching. --replace-warn applies the substitution
              # wherever the pattern is present and is a no-op where it is not.
              substituteInPlace "$unit" \
                --replace-warn \
                  'Environment=SECRETS_ENCRYPTION_KEY=%d/secrets-encryption-key' \
                  'Environment=SECRETS_ENCRYPTION_KEY=/var/lib/libvirt/secrets/secrets-encryption-key' \
                --replace-warn \
                  'LoadCredentialEncrypted=secrets-encryption-key:/var/lib/libvirt/secrets/secrets-encryption-key' \
                  ""
            done

            ${final.coreutils}/bin/chmod u+w "$out/lib/systemd/system/virt-secret-init-encryption.service"
            cat > "$out/lib/systemd/system/virt-secret-init-encryption.service" <<EOF
            [Unit]
            Before=virtsecretd.service
            Before=libvirtd.service

            [Service]
            Type=oneshot
            ExecStart=${libvirtCredentialInit}
            EOF
          ''
      );

  # nixos-26.11's neovim wrapper hardcodes the pre-0.13 desktop filename
  # (`share/applications/nvim.desktop`), while nixpkgs-unstable's neovim 0.13
  # installs `share/applications/org.neovim.nvim.desktop`. The editor profile
  # wraps the unstable unwrapped binary with the stable `programs.neovim`
  # wrapper, so the wrapper's postBuild fails on `rm .../nvim.desktop` before
  # the wrapper can even build. Discover the desktop file the unwrapped package
  # actually ships instead of naming one in either nixpkgs tree.
  wrapNeovimUnstable =
    neovim-unwrapped: attrs:
    let
      wrapped = prev.wrapNeovimUnstable neovim-unwrapped attrs;
      oldDesktopBlock = ''
        rm $out/share/applications/nvim.desktop
        substitute ${neovim-unwrapped}/share/applications/nvim.desktop $out/share/applications/nvim.desktop \
          --replace-warn 'Name=Neovim' 'Name=Neovim wrapper'
      '';
      newDesktopBlock = ''
        for desktop in ${neovim-unwrapped}/share/applications/*.desktop; do
          name="$(basename "$desktop")"
          rm "$out/share/applications/$name"
          substitute "$desktop" "$out/share/applications/$name" \
            --replace-warn 'Name=Neovim' 'Name=Neovim wrapper'
        done
      '';
    in
    wrapped.overrideAttrs (old: {
      postBuild =
        let
          oldPostBuild = old.postBuild or "";
          strip = builtins.unsafeDiscardStringContext;
        in
        if prev.lib.hasInfix (strip oldDesktopBlock) (strip oldPostBuild) then
          prev.lib.replaceStrings [ oldDesktopBlock ] [ newDesktopBlock ] oldPostBuild
        else
          oldPostBuild;
    });

  neovimUtils = prev.neovimUtils.override {
    wrapNeovimUnstable = final.wrapNeovimUnstable;
  };

  wrapNeovim =
    neovim-unwrapped:
    final.lib.makeOverridable (final.neovimUtils.legacyWrapper neovim-unwrapped);

  # qemu is in every host's closure through `nixos-shell-vm-manager`, and its
  # GUI support drags in gtk3 and sdl3 -> ibus. ibus does not cross-compile: its
  # Vala engine cannot find the freshly built `ibus-1.0` GIR.
  #
  #   VALAC ibus_engine_simple_vala.stamp
  #   error: Package `ibus-1.0' not found in specified Vala API directories
  #          or GObject-Introspection GIR directories
  #
  # That one failure cascades ibus -> sdl3/gtk3 -> sdl2-compat -> qemu ->
  # nixos-shell-vm-manager, i.e. the whole host.
  #
  # These boards run their guests with `-nographic`; there is no display to draw
  # on, so the GUI backends are dead weight in the cross closure. Disable them
  # for cross builds only -- native builds keep the unchanged qemu and its cache
  # hits. Remove once ibus cross-compiles with introspection.
  qemu =
    if prev.stdenv.buildPlatform == prev.stdenv.hostPlatform then
      prev.qemu
    else
      builtins.trace
        "WARNING: local nixpkgs qemu cross-build workaround overlay is active; it disables qemu's sdl/gtk backends because their ibus dependency does not cross-compile. Remove it once nixpkgs fixes the ibus vapigen 'ibus-1.0 not found' failure."
        (prev.qemu.override {
          sdlSupport = false;
          gtkSupport = false;
        });

  # legcord loads Venmic's prebuilt `venmic-x64.node` only when a Discord
  # screen share requests audio. That ELF begins its first (executable) LOAD
  # segment at vaddr 0, with `.init` at 0x2cc and `.plt` at 0x2f0. patchelf
  # 0.15.2 grows the program-header table into that address range when adding
  # the RUNPATH, relocates `.init`/`.plt` to the end of the file and leaves
  # DT_INIT pointing at the old 0x2cc. `dlopen` therefore jumps into the
  # program headers and the main Electron process segfaults (`_init
  # (venmic-x64.node + 0x2cc)` in the coredump). patchelf 0.19.2 keeps the code
  # in place by moving the program-header table to the end instead.
  legcord = prev.legcord.overrideAttrs (old: {
    nativeBuildInputs = [ prev.patchelfUnstable ] ++ old.nativeBuildInputs;
  });
}
