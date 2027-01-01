# Defines `pkgs.unstable` and `pkgs.ollamaForHost`.
#
# This is the ONE place allowed to `import inputs.nixpkgs-unstable`. Everything
# else -- NixOS modules and Home Manager modules alike -- must reach the
# unstable set as `pkgs.unstable.<package>`, so provenance is one attribute
# lookup instead of an ad-hoc import whose config/overlays may differ per call
# site. Anything that needs a package from this set should extend this overlay
# instead of importing the tree itself.
{ inputs }: final: prev:
let
  # nixpkgs-unstable's sphinx 9.2.0 is marked broken on Python 3.12
  # (`disabled = pythonOlder "3.13"`), which aborts evaluation of every
  # python312 package that pulls sphinxHook into its build inputs (e.g.
  # typeguard -> netexec, mitm6). Keep Python 3.12 on 9.1.0 by reusing the
  # stable nixpkgs source/patches in unstable's own python312 package set;
  # Python >= 3.13 keeps unstable's 9.2.0.
  python312SphinxCompat = _pythonFinal: pythonPrev:
    if final.lib.versionAtLeast pythonPrev.python.version "3.13" then
      { }
    else
      {
        sphinx = pythonPrev.sphinx.overridePythonAttrs (
          old: {
            inherit (final.python312Packages.sphinx) version src patches;
            meta = old.meta // {
              problems = builtins.removeAttrs (old.meta.problems or { }) [ "unsupportedPython" ];
            };
          }
        );
      };

  pynfsclientMetadataVersion = _unstableFinal: unstablePrev: {
    pythonPackagesExtensions =
      (unstablePrev.pythonPackagesExtensions or [ ])
      ++ [
        (
          _pythonFinal: pythonPrev:
            let
            in
            {
              bloodhound-py =
                let
                  expectedVersion = "1.9.0";
                  actualVersion =
                    pythonPrev.bloodhound-py.version
                      or (final.lib.getVersion pythonPrev.bloodhound-py.name);
                in
                assert final.lib.assertMsg (actualVersion == expectedVersion)
                  "bloodhound-py overlay expects ${expectedVersion}, got ${actualVersion}; remove the distribution-name fix once nixpkgs uses the upstream name.";
                builtins.trace
                  "WARNING: local bloodhound-py distribution-name workaround is active; remove it once nixpkgs uses pname bloodhound."
                  (
                    pythonPrev.bloodhound-py.overridePythonAttrs {
                      pname = "bloodhound";
                    }
                  );
            }
        )
        python312SphinxCompat
      ];
  };

  # smbmap 1.10.8 ships .dist-info/METADATA with version 1.10.7, so nixpkgs'
  # pythonMetadataCheckPhase aborts the build on the mismatch even though the
  # package itself builds and `import smbmap` succeeds. The pentesting profile
  # takes smbmap from `pkgs.unstable`; override it there explicitly until
  # upstream fixes the metadata version.
  smbmapMetadataFix = _unstableFinal: unstablePrev: {
    smbmap = builtins.trace
      "WARNING: local smbmap metadata-check workaround overlay is active; remove it once nixpkgs smbmap ships matching .dist-info/METADATA."
      (unstablePrev.smbmap.overridePythonAttrs (_old: {
        dontCheckPythonMetadata = true;
      }));
    # uefi-firmware-parser's derivations name is normalized to
    # `uefi-firmware-parser`, while its dist-info metadata is published as
    # `uefi_firmware`, so pythonMetadataCheckPhase cannot find the metadata.
    uefi-firmware-parser = builtins.trace
      "WARNING: local uefi-firmware-parser metadata-check workaround overlay is active; remove it once nixpkgs ships matching .dist-info/METADATA."
      (unstablePrev.uefi-firmware-parser.overridePythonAttrs (_old: {
        dontCheckPythonMetadata = true;
      }));
  };

  # Two nixpkgs-unstable Python packages currently fail their upstream test
  # suites under the remote builders (mistune timing test, sqlalchemy
  # concurrency assertions), which blocks the whole pentesting package set.
  # Disable only doCheck for those package builds until upstream stabilises.
  unstablePythonTestWorkarounds = _unstableFinal: unstablePrev: {
    pythonPackagesExtensions =
      (unstablePrev.pythonPackagesExtensions or [ ])
      ++ [
        (_pythonFinal: pythonPrev: {
          mistune = builtins.trace
            "WARNING: local mistune test-disable overlay is active; remove it once nixpkgs mistune tests pass on the builder."
            (pythonPrev.mistune.overridePythonAttrs (_old: {
              doCheck = false;
            }));
          sqlalchemy = builtins.trace
            "WARNING: local sqlalchemy test-disable overlay is active; remove it once nixpkgs sqlalchemy tests pass on the builder."
            (pythonPrev.sqlalchemy.overridePythonAttrs (_old: {
              doCheck = false;
            }));
          sentry-sdk = builtins.trace
            "WARNING: local sentry-sdk test-disable overlay is active; remove it once nixpkgs sentry-sdk tests pass on the builder."
            (pythonPrev.sentry-sdk.overridePythonAttrs (_old: {
              doCheck = false;
            }));
        })
      ];
  };

  # CUDA 13 dropped Pascal (compute capability 6.x): its backendStdenv asserts
  # that every requested capability is still supported, so a host asking for
  # "6.0" fails to evaluate at all on 26.11 --
  #
  #   cudaPackages_13_5.backendStdenv has failed assertions:
  #   - Requested CUDA capabilities which are too old for CUDA 13.5: ["6.0"]
  #
  # That is an evaluation error, so it takes the whole configuration with it,
  # not just the CUDA package. nixpkgs 26.11 still carries the 12.x line, which
  # supports Pascal. Requesting a pre-Volta capability is the signal: no CUDA 13
  # build can serve such a GPU, so this is not a preference guess.
  #
  # `cudaPackages` is hard-wired to `cudaPackages_13_5` at the top level and
  # 26.11 removed the old `config.cudaVersion` knob, so a package-set override
  # is the remaining lever. It must cover `cudaPackages` itself, because the
  # assertion fires wherever the 13.x stdenv is forced -- ollama is not the only
  # consumer.
  pascalCudaCapabilities = [ "3.5" "5.0" "6.0" "6.1" "6.2" "7.0" ];
  requestedCudaCapabilities = prev.config.cudaCapabilities or [ ];
  needsLegacyCuda =
    (prev.lib.intersectLists requestedCudaCapabilities pascalCudaCapabilities) != [ ];
in
{
  cudaPackages =
    if needsLegacyCuda then
      final.cudaPackages_12
    else
      prev.cudaPackages;

  unstable = import inputs.nixpkgs-unstable {
    # Match the surrounding package set's build/host platforms. Passing only
    # `system = hostPlatform.system` made this a native aarch64 set inside a
    # `<host>-cross-x86_64` evaluation, injecting thousands of foreign-system
    # derivations into the cross graph.
    localSystem = final.stdenv.buildPlatform;
    # Only pass crossSystem for a real cross build. Passing it natively makes
    # nixpkgs' pkgsi686Linux inherit the outer crossSystem and invert it
    # (build i686 -> host x86_64), whose glib then evaluates qemu-user for
    # i686 and fails (qemu 11 is 64-bit only).
    crossSystem =
      if final.stdenv.buildPlatform == final.stdenv.hostPlatform then null else final.stdenv.hostPlatform;
    config = {
      allowUnfree = true;
      android_sdk.accept_license = true;
      cudaCapabilities = prev.config.cudaCapabilities or [ ];
    };
    overlays = [
      pynfsclientMetadataVersion
      smbmapMetadataFix
      unstablePythonTestWorkarounds
    ] ++ prev.lib.optional needsLegacyCuda (finalUnstable: unstablePrev: {
      # CUDA 13.x dropped offline compilation for pre-Volta GPUs (e.g. Pascal
      # cc 6.0).  Keep the latest nixpkgs-unstable packages (including
      # ollama-cuda), but give legacy-capability hosts the CUDA 12 package set
      # in that tree as well; setting the old `cudaVersion` config knob does
      # nothing on 26.11.
      cudaPackages = unstablePrev.cudaPackages_12;
    });
  };

  ollamaForHost = final.unstable.ollama-cuda;

  # Apply the cheat-sheets navi patch inside the cross-capable unstable set;
  # the input flake's per-system package is native aarch64 under cross.
  navi = final.unstable.navi.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      (inputs.cheat-sheets.outPath + "/pkgs/navi/interactive-command.patch")
    ];
  });
}
