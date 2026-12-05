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
      ];
  };

  # Hosts with old GPUs (e.g. P100 / Pascal cc 6.0) need custom CUDA
  # architectures that miss the binary cache.  When a host opts in via
  # nixpkgs.config.ollamaPinToStable, ollama is pinned to stable nixpkgs
  # to reduce rebuild churn; every other host tracks the latest unstable
  # release.
  #
  # A second reason to pin, learned 2026-11-29: `unstable.ollama-cuda` is
  # BLOCKED for any host that sets `cudaCapabilities`. Such a host gets a
  # unique derivation, so it can never substitute -- it always builds locally,
  # and therefore cannot ride out a package that does not compile. The
  # CUDA-13 build in nixpkgs-unstable currently fails at
  #
  #   ggml/src/ggml-cuda/ggml-cuda.cu:102: fatal error: nvml.h: No such file
  #
  # in `ollama-llama-server-cuda_v13`, which fails the host's whole
  # `nixos-upgrade` (that is what took l-envil down on 2026-11-29, and it is
  # upstream's package, not a patch of ours). A host without `cudaCapabilities`
  # substitutes a normal ollama and never notices.
  #
  # So: a host that sets `cudaCapabilities` should also set
  # `ollamaPinToStable = true` until that upstream build works again.
  pinOllama = prev.config.ollamaPinToStable or false;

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
    system = final.stdenv.hostPlatform.system;
    config = {
      allowUnfree = true;
      android_sdk.accept_license = true;
      cudaCapabilities = prev.config.cudaCapabilities or [ ];
    } // prev.lib.optionalAttrs pinOllama
      {
        # CUDA 13.x dropped offline compilation for Pascal (cc 6.0).
        # Pin the CUDA toolkit major version so ollama-cuda continues
        # to build with P100 support on hosts that have one.
        cudaVersion = "12";
      };
    overlays = [
      pynfsclientMetadataVersion
    ];
  };

  ollamaForHost =
    if pinOllama
    then prev.ollama-cuda
    else final.unstable.ollama-cuda;
}
