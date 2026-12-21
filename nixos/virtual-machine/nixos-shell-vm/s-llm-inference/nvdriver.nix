{ config
, lib
, pkgs
, inputs
, ...
}:

let
  kernel = config.boot.kernelPackages.kernel;
  kernelVersion = kernel.modDirVersion;
  kernelBuild = "${kernel.dev}/lib/modules/${kernelVersion}/build";

  rustOverlay = inputs.rust-overlay.overlays.default;
  rustPkgs = pkgs.extend rustOverlay;
  rustToolchain = rustPkgs.rust-bin.stable."1.100.0".minimal.override {
    targets = [ "x86_64-unknown-none" ];
  };

  # dcr000/nvdriver gp100-int15: the GP100 (Tesla P100) signed runtime and
  # opt-in cold POST path. Checked 2026-12-21 against upstream v0.4.0
  # (84225abe) and master: upstream still does not POST a cold Pascal P100
  # (issue #488; cold_post_if_needed only covers GV100 and gp104/gp107, and a
  # cold GP100 is refused by legacy_runtime_capacity), nor does it have the
  # GP100 PMU clock/voltage plan (gp100_pmu/gp100_ladder) this host needs.
  # Upstream PR #1792 (Land GP100/P100 bring-up on current master) is open
  # and unmerged; track that instead of this fork once it lands. The bus-01
  # ladder patch and gp100-replay-01.bin are per-card data for this P100.
  nvdriverSource = pkgs.fetchFromGitHub {
    owner = "dcr000";
    repo = "nvdriver";
    rev = "819b8a0b039b12b569c4544ab0e4ce06d8cc2741";
    hash = "sha256-kDOrZ+OOvs3OrrLwQcwNqGKt5Oo9mJ4PB0w5Khpwet8=";
  };

  # The pre-GSP GPU firmware packs are copied byte-for-byte out of NVIDIA's
  # 580.178.04 kernel object; no code from that object is used.
  nvdriverFirmware = pkgs.stdenv.mkDerivation {
    pname = "nvdriver-firmware";
    version = "580.178.04";
    dontUnpack = true;

    nativeBuildInputs = [
      pkgs.coreutils
      pkgs.python3
      pkgs.gnutar
      pkgs.zstd
    ];

    buildPhase = ''
      runHook preBuild

      run=${pkgs.fetchurl {
        url = "https://us.download.nvidia.com/XFree86/Linux-x86_64/580.178.04/NVIDIA-Linux-x86_64-580.178.04.run";
        hash = "sha256-WXWobuRb/8tib1GuM9EWmxCBhqLqR61lHnLxP6S21vk=";
      }}
      skip=$(head -n 40 "$run" | sed -n 's/^skip=\([0-9][0-9]*\)$/\1/p' | head -n 1)
      test -n "$skip"

      mkdir -p unpack firmware
      tail -n +"$skip" "$run" \
        | zstd -dc \
        | tar -x -C unpack --no-same-owner kernel/nvidia/nv-kernel.o_binary

      python3 ${nvdriverSource}/tools/extract_gv100_firmware.py \
        --rm-object unpack/kernel/nvidia/nv-kernel.o_binary \
        --family all \
        --out "$PWD/firmware/nvidia-rs/580.178.04/gv100.fw" \
        --manifest "$PWD/gv100-firmware-pack.json"

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -d "$out/lib/firmware"
      cp -r firmware/nvidia-rs "$out/lib/firmware/"
      # gp100-int15 also needs linux-firmware's nvidia/gp100 GR/ACR set and
      # its nvidia/gm200 FECS/GPCCS bootloader targets; include only those
      # two directories instead of the full multi-GB linux-firmware tree.
      install -d "$out/lib/firmware/nvidia"
      cp -rL ${pkgs.linux-firmware}/lib/firmware/nvidia/gp100 "$out/lib/firmware/nvidia/gp100"
      cp -rL ${pkgs.linux-firmware}/lib/firmware/nvidia/gm200 "$out/lib/firmware/nvidia/gm200"
      # Our card's stock 580.196.07 PMU surface members and request bodies,
      # cut into the branch's v1 replay image (bus 01, first 23 records).
      install -m 0644 ${./gp100-replay-01.bin} "$out/lib/firmware/nvidia-rs/gp100-replay-01.bin"
      runHook postInstall
    '';
  };

  makeArgs = kernel.commonMakeFlags ++ [
    "KERNEL_UNAME=${kernelVersion}"
    "KERNEL_SOURCES=${kernelBuild}"
    "KERNEL_OUTPUT=${kernelBuild}"
    "KBUILD_OUTPUT=${kernelBuild}"
    "DEPMOD=true"
    "INSTALL_MOD_STRIP=1"
    "INSTALL_MOD_DIR=updates/nvdriver"
    "RUSTC=${rustToolchain}/bin/rustc"
  ];

  nvdriver = pkgs.stdenv.mkDerivation {
    pname = "nvdriver";
    version = "0.3.2-${kernel.version}";
    src = nvdriverSource;
    patches = [ ../../../../patches/nvdriver-gp100-bus01-ladder.patch ];

    nativeBuildInputs = kernel.moduleBuildDependencies ++ [
      pkgs.kmod
      pkgs.python3
      rustToolchain
    ];

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild
      make ${lib.escapeShellArgs makeArgs} modules
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      make ${lib.escapeShellArgs makeArgs} INSTALL_MOD_PATH="$out" modules_install
      runHook postInstall
    '';
  };
in
{
  boot.extraModulePackages = lib.mkForce [ nvdriver ];

  # nvidia_rs has no PCI modalias table, so load it explicitly; stock nvidia
  # modules are fenced off even though their userspace still provides
  # nvidia-smi/libcuda.
  boot.kernelModules = lib.mkForce [ "nvidia_rs" ];

  boot.blacklistedKernelModules = lib.mkForce [
    "nouveau"
    "nova_core"
    "nvidiafb"
    "nvidia"
    "nvidia_uvm"
    "nvidia_modeset"
    "nvidia_drm"
  ];

  boot.extraModprobeConfig = lib.mkForce ''
    options nvidia_rs runtime_engines=1 pci_target=* uvm_sysfs_compat=1 gp100_cold_post=1 gp100_vram_reserve=3 gp100_pmu_rtos=4 gp100_pmu_step=15 gp100_pmu_perf=1 gp100_pmu_hub=1 p100_hbm_ndiv=62
    install nvidia /bin/false
    install nvidia_uvm /bin/false
    install nvidia_modeset /bin/false
    install nvidia_drm /bin/false
  '';

  hardware.firmware = [ nvdriverFirmware ];

  # nvidia_rs registers major 195 directly when the stock module is absent,
  # but unmodified libcuda/NVML still expect /dev/nvidiactl, /dev/nvidia0 and
  # /dev/nvidia-uvm; bind_dev_nodes.sh creates those aliases from the
  # nvidia-rs-* nodes. Wait for the late-hotplugged GPU to be bound first.
  systemd.services.nvdriver-devnodes = {
    description = "Create /dev/nvidia* aliases for nvidia_rs devices";
    after = [
      "systemd-modules-load.service"
      "systemd-udev-trigger.service"
    ];
    before = [
      "nvidia-persistenced.service"
      "ollama-gpu-ready.service"
      "ollama.service"
      "container@s-llm-inference-container.service"
    ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.util-linux
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      TimeoutStartSec = "5min";
    };
    script = ''
      set -euo pipefail
      for _attempt in $(seq 1 1200); do
        if [[ -c /dev/nvidia-rs-rmapi-ctl && -c /dev/nvidia-rs-rmapi-gpu0 ]]; then
          break
        fi
        sleep 0.25
      done
      [[ -c /dev/nvidia-rs-rmapi-ctl && -c /dev/nvidia-rs-rmapi-gpu0 ]]
      ${pkgs.bash}/bin/bash ${nvdriverSource}/tools/bind_dev_nodes.sh --bind
    '';
  };

  systemd.services.ollama-gpu-ready.after = [ "nvdriver-devnodes.service" ];
  systemd.services.nvidia-persistenced.after = [ "nvdriver-devnodes.service" ];

  # ollama.service runs with DevicePolicy=closed and names the stock NVIDIA
  # char devices; nvidia_rs exposes the GPU/UVM through /dev/nvidia0 and the
  # bound /dev/nvidia-uvm alias, so allow those paths explicitly or CUDA init
  # in the sandbox fails with error 999.
  systemd.services.ollama.serviceConfig.DeviceAllow = [
    "/dev/nvidia0 rwm"
    "/dev/nvidia-uvm rwm"
  ];
}
