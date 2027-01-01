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

## Building and deploying from an x86_64 builder (mandatory)

The `-cross-x86_64` attribute is the **only** supported way to build or deploy
an aarch64 host from an x86_64 builder. Its `nixpkgs.buildPlatform` is
`x86_64-linux` while `hostPlatform` stays `aarch64-linux`, so every derivation
in the graph has `system = x86_64-linux` (the only other system values are Nix-internal
`builtin` fetchurl derivations, which never invoke a platform builder); the
built system is still aarch64.

- **Never realise a native aarch64 attribute on x86_64.** `s-sigma` and
  `s-tau` have no emulated aarch64 binfmt/extra-platforms at all and never
  advertise an aarch64-linux builder; an accidental native aarch64 graph fails
  loudly with a platform mismatch instead of spawning qemu-aarch64. Every
  aarch64 target is built as its `<host>-cross-x86_64` graph (x86_64-linux
  derivations) on those x86_64 builders. There is no aarch64 builder in the
  fleet: `l-portal` is mandatory-remote (`max-jobs = 0`) like `s-nodus` and is
  not a builder server. The `mk-sd-image.sh` scripts also refuse a native
  aarch64 attribute on x86_64.
- **Always pass `--no-reexec` to `nixos-rebuild` when deploying a cross build
  from an x86_64 builder.** nixos-rebuild-ng re-execs into the built system's
  `config.system.build.nixos-rebuild` — for an aarch64 target that is an
  aarch64 binary, even though the graph was compiled on x86_64 — which runs
  under qemu-aarch64 or fails with Exec format error on x86_64. The environment
  variable it checks is `_NIXOS_REBUILD_REEXEC` (`NIXOS_REBUILD_REEXEC_ENV` in
  `services.py`), **not** `NIXOS_REBUILD_REEXEC_ENV`; setting the latter does
  nothing. `scripts/deploy-cross.sh` passes `--no-reexec` and sets
  `_NIXOS_REBUILD_REEXEC=1`, and rejects the wrong variable.

Verify and deploy `s-nodus-cross-x86_64` from an x86_64 builder:

```bash
scripts/verify-cross-build.sh .#s-nodus-cross-x86_64
nix build .#nixosConfigurations.s-nodus-cross-x86_64.config.system.build.toplevel
nixos-rebuild boot --flake .#s-nodus-cross-x86_64 \
  --target-host deadbeef@100.64.0.18 --sudo --no-reexec
# or, with the preflight guard and one-shot wrapper:
scripts/deploy-cross.sh boot .#s-nodus-cross-x86_64 \
  --target-host deadbeef@100.64.0.18 --sudo
```

To prove the graph is entirely x86_64 (and that no qemu-aarch64 child is
running):

```bash
drv=$(nix eval --raw .#nixosConfigurations.s-nodus-cross-x86_64.config.system.build.toplevel.drvPath)
nix derivation show -r "$drv" \
  | jq -r '(.derivations // .) | [.[].system] | unique'   # => ["builtin","x86_64-linux"]
pgrep -a qemu-aarch64 || true                             # => no output
```

### Incident recorded 2026-12-27 on s-sigma

A detached
`nix build --option builders "" .#nixosConfigurations.s-nodus.config.specialisation."cobalt-router-new".configuration.system.build.toplevel`
targeted the native aarch64 output on x86_64 s-sigma and stuck for 3h23m at
`linux-6.18.55.drv`, with load ~100 on 64 threads and 1175 `qemu-aarch64`
processes. In parallel an unbounded tmux loop ran `nixos-rebuild boot --flake
...#s-nodus-cross-x86_64 --target-host ...` after
`export NIXOS_REBUILD_REEXEC_ENV=1`; because nixos-rebuild-ng checks
`_NIXOS_REBUILD_REEXEC`, it still re-exec'd into the cross system's
host-platform aarch64 `nixos-rebuild-ng`/`python3`/`nix` under qemu-aarch64.
The fixes are: no emulated Nix platform on x86_64 builders, preflight
verification that rejects native aarch64 graphs and foreign-system
derivations, `--no-reexec` in the deploy/upgrade path, and bounded
`dev-updaters/start-all.yaml` loops instead of `while :`. Several package-set
and module sources also injected native aarch64 derivations into cross graphs
and are fixed: `pkgs.unstable` imports nixpkgs-unstable with the surrounding
`localSystem`/`crossSystem` (and omits `crossSystem` when native so
`pkgsi686Linux` is not inverted), Home Manager on the l-portal hosts uses
`useGlobalPkgs` (no separate native nixpkgs instantiation), the cheat-sheets
`navi` patch is applied inside the cross-capable unstable set, and
`modules/nixos/container-cross-build.nix` makes nested `nixos-containers`
reuse the host cross `pkgs` plus `hostPlatform`/`buildPlatform` (the stock
inner evaluator passed only `hostPlatform`, instantiating all rendered
containers as native aarch64 systems). The s-nodus kernel overlay also carries
the yascreen/spandsp cross fixes because s-nodus does not import
`profiles.nixos.nixpkgs.local-overlays`.

Verified on 2026-12-29:
- `scripts/verify-cross-build.sh .#l-portal-cross-x86_64`:
  `derivations=17739 platform=x86_64-linux builtin-fetchurl=167`, zero foreign
  systems.
- `scripts/verify-cross-build.sh .#s-nodus-cross-x86_64` from x86_64 l-esp:
  `derivations=8435 platform=x86_64-linux builtin-fetchurl=156`, zero foreign
  systems; s-nodus-nixos-hardware-cross evaluates
  `host=aarch64-linux build=x86_64-linux`.
- From x86_64 l-esp, `scripts/deploy-cross.sh boot` and then `switch` for
  `.#s-nodus-cross-x86_64` to `deadbeef@100.64.0.18` completed with
  `--no-reexec`; `qemu-aarch64` on l-esp was 0 before, during and after the
  build/deploy. The deployed s-nodus generation is
  `vdyclcjaqryh6dxd8vsik9hpncmky1j5-nixos-system-s-nodus-sd-card-26.11.20261228.c0e0185`.
  The cross build ran natively on the x86_64 builders (l-esp/s-sigma/s-tau)
  with no qemu-aarch64 child processes; one copy relay was needed to import
  s-sigma-signed paths to s-nodus, then the boot/switch succeeded.

Live s-sigma state check (2026-12-29): the incident's two unbounded tmux
`while :` deploy/reboot loops and the stuck `fleet-prebuild.service` (native
aarch64 l-portal build, 10 residual `qemu-aarch64` processes) were stopped;
`qemu-aarch64` count is now 0 and `fleet-prebuild.service` is failed/stopped
rather than activating. s-sigma itself still runs the old generation
`nmlsyiqpxazcy8zy2xi5pajqvww13c3j-nixos-system-s-sigma-26.11.20261223.a70507a`;
switching it from s-agents was not done because it would restart the s-agents
VM that runs this session and its full config eval is slow; it will pick up
the new cross-selection/loop guards on the next operator rollout. No deploy was
run from s-agents.

### Fleet-prebuild and l-portal

Before this change `fleet-prebuild` chose `<host>-cross-x86_64` only when
`local.nix.autoUpgrade.crossBuild` was set. `l-portal` did not set it (and its
unconditional widevine reference would have failed cross), so the s-sigma
prebuild authority warmed the native aarch64 `l-portal` closure under
qemu-aarch64. Now `l-portal` opts into `crossBuild` (with widevine gated out of
cross closures exactly like `l-portal-unstable`), and `fleet-prebuild` selects
`<host>-cross-x86_64` for **every** aarch64 host and refuses to realise a
toplevel whose system differs from the builder system. The live stuck
`fleet-prebuild.service` and its 10 residual `qemu-aarch64` processes were
stopped on 2026-12-29; until s-sigma is redeployed with this configuration its
timer still has the old behaviour and must be checked when deploying.

## Patches we carry

| package | file patched | symptom without it | fix |
| --- | --- | --- | --- |
| `pkgs.writers` (all `writeDash`/`writePython3`/`writePyPy3` users) | `pkgs/build-support/writers/scripts.nix` — `patches/nixpkgs-writers-build-platform-check.patch` | `pythoncheck.sh: .../dash-aarch64-unknown-linux-gnu-0.5.13.6/bin/dash: cannot execute binary file: Exec format error` (exit 126) | `makePythonWriter` builds its `check` with `buildPackages.dash` instead of the `writeDash` default, which reads `pkgs.dash` (the host set). Only applied when the nixpkgs tree lacks the upstream fix (`buildPackages.writers.writeDash "pythoncheck.sh"`); 26.11 still needs it, nixpkgs-unstable already has it. |
| `pkgs.writers` import | overlay re-imports the patched `writers` | — | via `prev.callPackages` (the file takes `callPackages` and reads `buildPackages`/`lib`/`pkgs`/`stdenv` from scope). |
| `gh` (+ fish completions) | `Makefile` via `postPatch` | `aarch64-unknown-linux-gnu-gcc: error: unrecognized command-line option '-m64'` | gh's Makefile clears `GOOS`/`GOARCH` with make-variable *assignments*, which do not touch the environment, so its build-time helper `script/build.go` was cross-compiled. The patch builds it with `GOARCH=amd64` and `CC=<buildPackages.stdenv.cc>`. Verified: `.gh-wrapped` is `ELF 64-bit LSB executable, ARM aarch64`. |
| `yascreen` | `Makefile.main` via `postPatch` | `gcc-ar: command not found` during cross build | The Makefile hardcodes bare `gcc-ar`/`gcc-ranlib`; the cross stdenv provides only the target-prefixed names. `postPatch` substitutes `${prev.stdenv.cc.targetPrefix}gcc-ar` / `gcc-ranlib`. |
| `spandsp3` | `src/Makefile.am` via `postPatch` | `../src/spandsp.h:48:10: fatal error: tiffio.h: No such file or directory` while compiling build-platform helpers | The helper rules call `$(CC_FOR_BUILD)` without include flags; `postPatch` adds the target libtiff/libjpeg/libxml2/audiofile/libsndfile dev include dirs to every `$(CC_FOR_BUILD) -o make_` rule. Applied in `overlays/modifications.nix` and the s-nodus kernel overlay. |
| `perlPackages.*` | `pkgs/development/perl-modules/generic/default.nix` — `patches/nixpkgs-perl-build-platform-nativeperl.patch` | `Can't load module IO, dynamic loading not available in this perl` | `nativeBuildInputs ++ [ perl.mini ]` is wrong under cross: `perl.mini` resolves to the *same* drv as `perl` (the aarch64 one). The patch uses `perl.__spliced.buildHost` (the build-platform perl, which `fullperl` in the same file already used). Installed via `perl5.passthru.pkgs.overrideScope`, because `perl-packages.nix` closes over its own `buildPerlPackage` — overriding `perlPackages.buildPerlPackage` does not reach the modules (verified: drvPath unchanged). |
| `pkgs.perl5` / `pkgs.perlPackages` | overlay | — | repointed at the patched scope above. |
| `frr` | installed `bin/` and `libexec/frr/` scripts (`frrinit.sh`, `frrcommon.sh`, `frr`, `watchfrr.sh`, `frr-reload`) via `postFixup` | cross-built FRR keeps literal `#!/bin/bash` and `#!/bin/sh` shebangs; NixOS has no `/bin/bash`, so `frr.service` fails with `status=203/EXEC`, BFD peers never form, and policy tables 1007/1008 have no BFD-gated default routes | `HOST_PATH="${prev.bash}/bin" patchShebangs --host --update $out/bin $out/libexec` (same fix as `clevis`), followed by a `postFixup` assertion that every shebang interpreter is under `/nix/store/`. Applied in `overlays/modifications.nix` and copied into `nixos/server/bpi-r4-pro-kernel-base.nix` because s-nodus does not import `profiles.nixos.nixpkgs.local-overlays`. |

## FRR helper shebangs (cobalt/new VPN egress)

The cobalt/new router (`s-nodus`) renders `upstream-selector`, `policy` and the
access containers from the production model. Site FS-110 assigns
`cobalt-clients-vpn` egress to `onyx`/`opal` as equal-cost members with
required liveness, and onyx/opal reach WAN over WireGuard udp/1637; platform
FS-470/FS-481/FS-483 assign the policy-routed tunnel, explicit ECMP behavior
selection and liveness authorization to the control-plane/NFM/renderers. The
model and rendered intent are therefore correct; the failure was in the NixOS
host/cross-build packaging layer.

Cross-built FRR 10.7.1 installed its shell helpers with literal `#!/bin/bash`
and `#!/bin/sh` shebangs (native x86 builds get store-bash shebangs from
fixup). On aarch64 NixOS there is no `/bin/bash`, so `frr.service` never
started (`203/EXEC`), no BFD peers existed, and policy tables 1007/1008 had no
default routes via `core-vpn-onyx`/`core-vpn-opal`; VPN-client traffic was
blackholed. The cross-only overlay in `overlays/modifications.nix` (and the
s-nodus local overlay) rewrites the installed `bin`/`libexec` shebangs against
the target aarch64 bash and fails the build if any interpreter still points
outside `/nix/store`.

Proof for a built cross FRR output:

```bash
scripts/check-frr-cross-shebangs.sh \
  "$(nix build --no-link --print-out-paths .#nixosConfigurations.s-nodus-cross-x86_64.pkgs.frr)"
```

The checker rejects `#!/bin/bash`, `#!/bin/sh`, any interpreter outside
`/nix/store`, and any shell shebang pointing at a non-aarch64 bash (for example
the x86_64 build bash). `scripts/test-cross-build-guard.sh` covers both the
reject and accept cases hermetically.

Verified on 2026-12-29:

- Cross FRR build from x86_64 (`system=x86_64-linux`): the rebuilt output is
  `/nix/store/zjzscxi0fsp3nz913zbvs0ciyafrssvp-frr-aarch64-unknown-linux-gnu-10.7.1`;
  `scripts/check-frr-cross-shebangs.sh` passed with every shell helper pointing
  at `/nix/store/30vd910d69kjmg53p8akmjd55n0z3bfr-bash-interactive-aarch64-unknown-linux-gnu-5.3p20/bin/{bash,sh}`
  and no `/bin/bash` or `/bin/sh` left. The build ran on x86_64 with no
  `qemu-aarch64` child processes (sampled max count 0).
- `scripts/deploy-cross.sh boot .#s-nodus-cross-x86_64 --target-host
  deadbeef@100.64.0.18 --sudo` from `s-sigma` deployed and rebooted `s-nodus`
  into `/nix/store/4b67xy2qs8ycmnabbwcsv9pvmbcygj75-nixos-system-s-nodus-sd-card-26.11.20261228.c0e0185`;
  host state `running` with no failed units and all 16 rendered containers
  running.
- In `upstream-selector`, `frr.service` is `active (running)`, `vtysh -d bfdd
  -c 'show bfd peers brief'` shows all four peers `up` (policy/upstream fabric
  pairs 10.1.0.20/21, 10.1.0.22/23 and their ULA equivalents), and both
  `ip route show table 1007` and `table 1008` have the ECMP default via
  10.1.0.20 and 10.1.0.22.
- A temporary client namespace on the `ap-clients-vpn` bridge (10.2.31.50 /
  fd42:dead:beef:231::50) reached both Cloudflare anycast endpoints through the
  VPN path: IPv4 1.1.1.1 3/3 ping + HTTPS, IPv6 2606:4700:4700::1111 3/3 ping
  + HTTPS. The test namespace and veth were removed afterwards.

### Live re-verification blocked: s-nodus offline (2026-12-31)

On 2026-12-31 the packaging-layer fix was re-verified, but the live s-nodus
acceptance step cannot be re-run: the board (100.64.0.18) is off the mesh.
Last successful handshake was 2026-12-30 04:36:59; s-sigma's nebula-mesh
journal has shown handshake timeouts to 100.64.0.18 since 2026-12-30 17:41
(45 lines since 17:40). s-agents, s-sigma and s-tau all fail to reach it
(`ssh: connect to host 100.64.0.18 port 22: Connection timed out`, `ping`
0 received), and the serial-console host (100.64.0.14) is itself unreachable.
s-nodus is bare metal (BPI-R4 Pro 4E; serial console ttyS0 is its primary
access), not a nixos-shell VM, libvirt domain or nixos-container, so no
control path in this repository can power-cycle or reach it.

Packaging-layer checks re-run on 2026-12-31:

```text
$ nix eval --no-write-lock-file --raw .#nixosConfigurations.s-nodus-cross-x86_64.pkgs.frr.outPath
/nix/store/zjzscxi0fsp3nz913zbvs0ciyafrssvp-frr-aarch64-unknown-linux-gnu-10.7.1
$ scripts/check-frr-cross-shebangs.sh <that path>   # exit 0, all aarch64 store bash
$ scripts/test-cross-build-guard.sh                 # all ok
$ nix eval --no-write-lock-file --raw .#nixosConfigurations.s-nodus-cross-x86_64.config.containers.upstream-selector.config.systemd.services.frr.serviceConfig.ExecStart
/nix/store/zjzscxi0fsp3nz913zbvs0ciyafrssvp-frr-aarch64-unknown-linux-gnu-10.7.1/libexec/frr/frrinit.sh start
$ nix derivation show <frr drv> | jq -r '.derivations[] | .system'
x86_64-linux
$ pgrep -a qemu-aarch64
(no output)
```

The evaluated `s-nodus-cross-x86_64` `upstream-selector` frr.service now
resolves to the patched frr (`zjzscxi0...`), not the broken `ivrdmswphh...`
with a literal `#!/bin/bash`. The live checks above from 2026-12-29
(frr.service active, BFD peers, tables 1007/1008, IPv4+IPv6 egress) remain
the most recent live evidence and can only be re-confirmed once the board is
reachable again.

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
scripts/verify-cross-build.sh .#l-portal-unstable-cross-x86_64
nix build .#nixosConfigurations.l-portal-unstable-cross-x86_64.config.system.build.toplevel
```

The overlay emits a `trace` warning naming the `writers` workaround while a
cross build evaluates on a nixpkgs tree that still needs it (26.11); trees that
already contain the upstream fix (nixpkgs-unstable) skip it. The perl and `gh`
workarounds are silent.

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

## Moose / X11-XCB

- **Moose** compiled a test object then `dlopen()`ed it. HasCompiler already
  guards this with `$Config{usecrosscompile}`, but a nixpkgs cross perl reports
  that as `undef`, so the guard never fired:
  `patches/perl-Moose-skip-compiler-load-when-cross.patch` makes the load
  unconditional. The override lives in the perl *scope*, not on
  `perlPackages.Moose`, because Moose's dependents capture the attribute when
  they are defined.
- **X11-XCB**'s XS generator runs at build time and `require`s
  XML::Descent/XML::Parser/XML::TokeParser, which load XS. It was resolving the
  host (aarch64) copies; the scope override adds the build-platform modules to
  its `nativeBuildInputs`.

## widevine-cdm-lacros (only remaining cross failure)

The [nixos-aarch64-widevine] overlay puts `widevine-installer` in `buildInputs`
and then *runs* it from `installPhase`. Under cross that is the aarch64 binary
("widevine-installer: command not found"), and the tools it shells out to (curl,
unsquashfs, python3) were only reachable because they sat beside it in
`buildInputs`. `nixos/laptop/l-portal-unstable/default.nix` moves them to
`nativeBuildInputs` and replaces the installer with a patched one, because the
upstream AsahiLinux script refuses to run unless `uname -m` is aarch64 -- wrong
for a cross build, where the target is aarch64 but the builder is x86_64.

Note `subtractLists` on the derivation does not remove the spliced entry
(`widevine-installer-aarch64-unknown-linux-gnu` is a different object); filter
by name instead.

Status: `buildInputs == [ ]` is confirmed, and the patched installer substitutes
`if false; then` correctly when built standalone, but the invocation from
`widevine-cdm-lacros` still reports the arch guard. This is the one package
outside the cross working set.

## Measured state

For `l-portal-unstable-cross-x86_64` on 26.11:

- **builds**: the kernel (`linux-aarch64-unknown-linux-gnu-6.18.66`, verified
  `file Image` -> `Linux kernel ARM64 boot executable Image, little-endian, 4K
  pages`), `gh`, `i3`, `xlayoutdisplay`, `tk`, `texlive`, `clevis`, `luksmeta`,
  the initrd, and every perl module including `Moose`, `Any-Moose`,
  `MouseX-NativeTraits` and `X11-XCB`.
- **fails**: `widevine-cdm-lacros`, plus `etc`, `set-environment`,
  `etc-pam-environment` and the system closure that depend on it.
- **disabled**: `kubectl`.

[nixos-aarch64-widevine]: https://github.com/epetousis/nixos-aarch64-widevine

## Further fixes

- **`ibusMinimal`** — its own by-name attribute
  (`{ ibus }: ibus.override { libOnly = true; }`), evaluated from the pre-overlay
  ibus, so patching `ibus`/`ibus-with-plugins` did not reach it. It is the copy
  `sdl3` pulls in, and via sdl3 also ffmpeg, sdl2-compat, alsa-plugins,
  espeak-ng and speech-dispatcher (found with `nix-store -q --referrers` on the
  failing drv, whose only referrers were sdl3 derivations). `libOnly` drops the
  ibus-1.0 vapi/gir but still compiles the Vala engine, so under cross it maps to
  the full ibus, which builds.
- **`vips`** — build-machine cc/c++, then a bare `ar`/`gcc-ar` probe, then a
  `#!/usr/bin/env python3` doc script patchShebangs misses. Docs disabled for
  cross and the empty `devdoc` output dropped.
- **`fish`** — `xtask` (build machine) inherited the target pcre2 through
  `PKG_CONFIG_PATH`; fixed in `env`.
- **`Tk` 8.6.16** — gcc 16 rejects assigning through `strchr()`'s const result
  (`patches/tk-gcc16-strchr-const.patch`).
- **`perl5.42.3-Tk`** — its PNG subdir builds `imgPNG.o` against libpng but never
  gets an include path: `No rule to make target 'png.h'`. nixpkgs already lists
  libpng in buildInputs; Tk's bundled makefiles use their own `PNGINC`/`PNGLIB`,
  which `makeMakerFlags` now supplies.
- **Qt6 Quick stubs** — `ksnip`, `flameshot`, `wireshark` (via `withQt = false`).

## Fixes added after the first blocker report

- **`ibusMinimal`** — own by-name attribute
  (`{ ibus }: ibus.override { libOnly = true; }`) evaluated from the pre-overlay
  ibus, so patching `ibus`/`ibus-with-plugins` missed it. It is the copy `sdl3`
  pulls in (found with `nix-store -q --referrers`), and via sdl3 also ffmpeg,
  sdl2-compat, alsa-plugins, espeak-ng, speech-dispatcher.
- **`texlive`** — a callPackage whose `perlPackages` argument is bound before the
  overlay runs, so it rebuilt an env around the unpatched Tk. Re-supplied via
  `texlive.override { inherit perlPackages; }`. This cleared texlive, asciidoc,
  clevis, luksmeta and the initrd from the failure list.
- **`i3status-rust`** — `ring`/`boring-sys` got the host's `-m64`. `CFLAGS`
  alone does nothing and the unwrapped gcc cannot be used (no crt/libc:
  "cannot find Scrt1.o"). `CARGO_BUILD_TARGET` plus explicit
  `CC_`/`AR_`/`CFLAGS_` for the triple fixes it.
- **`xdg-desktop-portal-xapp`** — meson build-machine cc + glib code generators
  (`gdbus-codegen`, `glib-compile-resources`), which live in `glib.dev`, not
  `glib.out`.
- **`vips`**, **`fish`**, **`perl Tk` (PNGINC)**, **`Tk` 8.6.16 (gcc 16)** — see
  the table above.

How `perl.withPackages` is actually reachable: `perl/default.nix` has
`withPackages = f: buildEnv.override { extraLibs = f pkgs; }` and
`pkgs = perlPackages // (overrides pkgs)`, so only the `overrides` interpreter
argument changes what `withPackages` sees; patching `perlPackages` or
`passthru.pkgs` left the env drv byte-identical (verified). `overrides` must
build from `prev.perlPackages`, since returning `pk.Tk` recurses infinitely.

## Correcting an earlier testing error

Several "this builds" conclusions earlier in the session were invalid:
`nix build <drvpath>` only *prints* the store path and exits 0; it does not
build. Re-checking with `nix-store --realise` is what surfaced the real failures,
including the `png.h` one and the `iusstatus-rust` `-m64`.

## Remaining BLOCKED: texlive's upmendex ICU link

`texlive-bin-big` fails while linking `upmendex`:

```
ld.bfd: sort.o: undefined reference to symbol 'ucol_openRules_78'
libicui18n.so.78: error adding symbols: DSO missing from command line
collect2: error: ld returned 1 exit status
```

`upmendex` links ICU but omits `-licui18n`. Adding it via `LIBS`/`ICU_LIBS` is
the obvious fix, but `texlive-bin` goes through `splice.nix` and cannot be
overridden by attribute name -- every attempt aborted evaluation there:

```
… while evaluating a branch condition
  at pkgs/top-level/splice.nix:62:9
```

So this needs a seam other than an attribute override (patching the texlive
source or overriding `texlive.bin`, which is reached through the same splice).

## BLOCKED: build machine offline

The cross build has to run on s-tau (100.64.0.17). At the time of writing that
machine and s-sigma (100.64.0.16) are unreachable:

```
100.64.0.13  ssh: connect to host 100.64.0.13 port 22: Connection timed out
100.64.0.14  ssh: connect to host 100.64.0.14 port 22: Connection timed out
100.64.0.16  ssh: connect to host 100.64.0.16 port 22: Connection timed out
100.64.0.17  ssh: connect to host 100.64.0.17 port 22: Connection timed out
100.64.0.18  s-nodus  (reachable)
```

This is not a routing fault on the building side: `nebula-mesh.service` is
active, `nebula.mesh` is UP at 100.64.0.10, and `ping -c 2 100.64.0.18` returns
2/2 packets at ~2 ms. s-nodus, reached over the same mesh, also cannot reach
.16 or .17, so those hosts are down.

Roughly 25 minutes of polling produced no recovery. Nothing in this repository
can bring them back.

### Resuming

Once s-tau answers, re-run:

```
nixos-rebuild boot --flake path:/home/deadbeef/github/nixos#l-portal-unstable-cross-x86_64 \
  --target-host deadbeef@100.64.0.14 --sudo --show-trace --no-reexec
```

and continue with whichever package fails next. The kernel already
cross-compiles, and every fix above was verified individually with
`nix-store --realise` -- note that `nix build <drvpath>` only prints the path and
does not build, which is what made several earlier conclusions wrong.

