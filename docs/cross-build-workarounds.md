# Cross-build workarounds (`-cross-x86_64` hosts)

The flake exposes `<host>-cross-x86_64` variants for every aarch64 host
(`l-portal-cross-x86_64`, `l-portal-unstable-cross-x86_64`,
`s-nodus-cross-x86_64`, `s-router-*-cross-x86_64`). They set
`nixpkgs.buildPlatform = x86_64-linux`, so the whole aarch64 system is
*compiled* on x86_64 hardware.

26.11 nixpkgs cannot build several of those packages under a cross stdenv. Each
workaround below lives in `overlays/modifications.nix`, is gated to
`buildPlatform != hostPlatform` so native builds are untouched, and is a local
patch we carry until the upstream fix lands.

**This file exists so every patch is explicit.** When you add a workaround, add
a row here in the same commit.

## Patches we carry

| package | file patched | symptom without it | fix |
| --- | --- | --- | --- |
| `pkgs.writers` (all `writeDash`/`writePython3`/`writePyPy3` users) | `pkgs/build-support/writers/scripts.nix` — `patches/nixpkgs-writers-build-platform-check.patch` | `pythoncheck.sh: .../dash-aarch64-unknown-linux-gnu-0.5.13.6/bin/dash: cannot execute binary file: Exec format error` (exit 126) | `makePythonWriter` builds its `check` with `buildPackages.dash` instead of the `writeDash` default, which reads `pkgs.dash` (the host set). |
| `pkgs.writers` import | overlay re-imports the patched `writers` | — | via `prev.callPackages` (the file takes `callPackages` and reads `buildPackages`/`lib`/`pkgs`/`stdenv` from scope). |
| `gh` (+ fish completions) | `Makefile` via `postPatch` | `aarch64-unknown-linux-gnu-gcc: error: unrecognized command-line option '-m64'` | gh's Makefile clears `GOOS`/`GOARCH` with make-variable *assignments*, which do not touch the environment, so its build-time helper `script/build.go` was cross-compiled. The patch builds it with `GOARCH=amd64` and `CC=<buildPackages.stdenv.cc>`. Verified: `.gh-wrapped` is `ELF 64-bit LSB executable, ARM aarch64`. |
| `perlPackages.*` | `pkgs/development/perl-modules/generic/default.nix` — `patches/nixpkgs-perl-build-platform-nativeperl.patch` | `Can't load module IO, dynamic loading not available in this perl` | `nativeBuildInputs ++ [ perl.mini ]` is wrong under cross: `perl.mini` resolves to the *same* drv as `perl` (the aarch64 one). The patch uses `perl.__spliced.buildHost` (the build-platform perl, which `fullperl` in the same file already used). Installed via `perl5.passthru.pkgs.overrideScope`, because `perl-packages.nix` closes over its own `buildPerlPackage` — overriding `perlPackages.buildPerlPackage` does not reach the modules (verified: drvPath unchanged). |
| `pkgs.perl5` / `pkgs.perlPackages` | overlay | — | repointed at the patched scope above. |

## Disabled, not fixed

| package | why |
| --- | --- |
| `kubectl` | kubernetes' `hack/lib/golang.sh` derives `GOARCH`/`CC` per target from `go env GOHOSTARCH`. nixpkgs sets `GOHOSTARCH` to the build platform, so kubernetes concludes it is cross-compiling to amd64 and wants the build gcc for its helpers while the arm64 output needs the cross gcc. No single `CC` satisfies both, and the surrounding wrappers add their own failures (`-m64` rejected, `gcc_arm64.S: no such instruction`, `patchShebangs`-rewritten hack scripts with an aarch64 bash). It is replaced by a stub that provides no `kubectl`, so anything needing it fails loudly. |

## Known remaining cross failures

- **`perl5.42.3-XML-Parser`, `XML-SAX-Expat`, `X11-XCB` and their dependents
  (`Moose`, `i3`, …)** — after the perl interpreter fix these get further and
  fail with:

  ```
  Couldn't find your C compiler
  Compilation failed in require at Makefile.PL line 4.
  ```

  `Makefile.PL` line 4 is `use Devel::CheckLib;`, which runs a compile probe.
  Two things are wrong at that point:

  1. `buildInputs` still contains the **host** perl
     (`perl-aarch64-unknown-linux-gnu-5.42.3`) — only `nativeBuildInputs` was
     fixed. `perlModules` are meant to *run* under the host perl, so this is
     correct for the installed module, but anything the build scripts load from
     `PERL5LIB` is the host perl's `Config`.
  2. The probe compiles with `$Config{cc}`-derived flags while `CC` is the
     cross `aarch64-unknown-linux-gnu-gcc` (verified: both stdenvs export `CC`
     correctly — `gcc` native, `aarch64-unknown-linux-gnu-gcc` cross — so this
     is not a missing-compiler problem), so the probe cannot succeed.

  Resolving it means teaching the perl module builder which compiler and
  `Config` each phase needs (build scripts vs the installed module), which is a
  larger change than the interpreter splice.

  **Partially fixed since this note was first written.** Putting a `cc` and `ar`
  on `PATH` in `perlPreHook` (the overlay does this) makes the
  `Devel::CheckLib` probes pass, and `XML-Parser` and `XML-SAX-Expat` now build
  (verified). What still fails is `ExtUtils::HasCompiler`, which is handed `CC`
  from the environment rather than `$Config{cc}`; pointing that at the build
  compiler gets past the *linker* mismatch (`skipping incompatible .../libc.so`)
  but then fails on the host perl's `CORE/reentr.h`:

  ```
  reentr.h:126:16: fatal error: crypt.h: No such file or directory
  ```

  The probe and the real XS build need different toolchains and different
  `CORE` headers, and no single `CC`/`PATH` satisfies both. That is the actual
  blocker for `Moose` -> `Any-Moose` -> `MouseX-NativeTraits` -> `X11-XCB` ->
  `i3`.
- **`kubectl`** — disabled, see above.

## Verifying

```
nix build .#nixosConfigurations.l-portal-unstable-cross-x86_64.config.system.build.toplevel
```

The overlay emits a `trace` warning naming the `writers` workaround while a
cross build evaluates; the perl and `gh` workarounds are silent.

## xlayoutdisplay (last remaining cross failure)

`xlayoutdisplay` (upstream package, patched by this repo) fails under cross for
two reasons in its own Makefile:

1. It invokes bare `g++`, `cc` and `pkg-config` from `PATH`. The cross stdenv
   only provides `aarch64-unknown-linux-gnu-g++`, so the build dies with
   `g++: command not found` (exit 127).
2. Once a compiler is supplied, `pkg-config` still returns no libraries, so the
   link fails on the X11 symbols:

   ```
   xutil.cpp: undefined reference to `XCloseDisplay'
   collect2: error: ld returned 1 exit status
   ```

Putting prefixed toolchain symlinks on `PATH` fixes (1) and was verified to get
past the compile phase; (2) needs the package's `pkg-config` wiring ported to the
cross environment and is **not** fixed.

## xlayoutdisplay

Fixed in the overlay. Its Makefile calls bare `g++`/`cc`/`pkg-config` from
PATH; under cross the prefixed names are all that exist, and every *spliced*
view of `pkg-config` in a cross package set (`final.buildPackages`,
`final.pkgsBuildHost`, the stdenv's `nativeBuildInputs`) resolves to
`aarch64-unknown-linux-gnu-pkg-config-wrapper`, i.e. a host tool used as a
build tool. The overlay supplies prefixed toolchain symlinks under the bare
names, takes `pkg-config` from a native instantiation of the same nixpkgs, and
points `PKG_CONFIG_PATH` at the host `.pc` files.

Verified: `cross.xlayoutdisplay` builds
(`/nix/store/7knwl38s6m7y0wpih4m6ib8qnbp4vp4m-xlayoutdisplay-aarch64-unknown-linux-gnu-1.5.1`),
native is unchanged.

## Measured state

For `l-portal-unstable-cross-x86_64` on 26.11, after the workarounds above:

- **kernel**: builds. `linux-aarch64-unknown-linux-gnu-6.18.66`, verified with
  `file Image` -> `Linux kernel ARM64 boot executable Image, little-endian, 4K
  pages`. This is the artifact that motivated the cross variants.
- **verified individually**: `gh` (`.gh-wrapped` is `ELF 64-bit LSB executable,
  ARM aarch64`), `perl5.42.3-XML-Parser`, `perl5.42.3-XML-SAX-Expat`,
  `xlayoutdisplay`.
- **still failing**: `perl5.42.3-Moose` and everything above it
  (`Any-Moose`, `MouseX-NativeTraits`, `X11-XCB`, `i3`), plus the packages that
  depend on those. The cause is the `ExtUtils::HasCompiler` / `CORE/reentr.h`
  layer described above.
- **disabled**: `kubectl`.

So the cross toplevel is **not** complete: it is blocked at perl XS modules via
Moose, one layer deeper than the interpreter and probe fixes above. The kernel
itself is unaffected by that blocker and is built.

## BLOCKED: perl XS modules cannot be cross-built on this tree

`perl5.42.3-Moose` fails in `ExtUtils::HasCompiler`:

```
reentr.h:126:16: fatal error: crypt.h: No such file or directory
```

This is **not** a splice mistake and there is no overlay fix. nixpkgs'
`pkgs/development/interpreters/perl/interpreter.nix` rewrites the built perl's
`Config_heavy.pl` on purpose:

```sh
# Remove dependencies on glibc and gcc
substituteInPlace "$out"/lib/perl5/*/*/Config_heavy.pl \
  --replace "${libcInc}" /no-such-path \
  --replace "${stdenv.cc}" /no-such-path ...
```

Confirmed in the store path:

```
incpth='... /no-such-path/lib/gcc/x86_64-unknown-linux-gnu/16.2.0/include /no-such-path/include ...'
locincpth='/no-such-path/include'
```

`crypt.h` lives in one of the blanked directories, so a nixpkgs-built perl can
never compile an XS module that includes system headers -- regardless of which
`CC` or `PATH` we provide. Reinstating those paths would reintroduce exactly the
glibc/gcc store dependencies the substitution exists to remove, so it cannot be
done in an overlay.

Consequence: `Moose` -> `Any-Moose` -> `MouseX-NativeTraits` -> `X11-XCB` ->
`i3` is unbuildable by this route, and the cross toplevel is therefore
incomplete. The kernel and the rest of the closure are unaffected.

