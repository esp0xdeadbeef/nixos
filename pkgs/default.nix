{ pkgs
, lib ? pkgs.lib
, system ? pkgs.stdenv.hostPlatform.system
}:

let
  isLinux = builtins.match ".*-linux" system != null;
  isI686 = system == "i686-linux";
  isX86_64Linux = system == "x86_64-linux";

  base = rec {
    admin-app = pkgs.callPackage ./admin-app { };
    autorecon = pkgs.callPackage ./autorecon { };
    mxbuild = pkgs.callPackage ./mxbuild { };
    netgear-admin = pkgs.callPackage ./netgear-admin { };
    prosafe-vlan = pkgs.callPackage ./prosafe-vlan { };
    cobalt-switch = pkgs.callPackage ./cobalt-switch { inherit prosafe-vlan cobalt-switch-bootstrap; };
    cobalt-switch-bootstrap = pkgs.callPackage ./cobalt-switch-bootstrap { };
    zyxel-dump = pkgs.callPackage ./zyxel-dump { };
  };
in
base
// lib.optionalAttrs (isLinux && !isI686) {
  android-emulator-sdk = pkgs.callPackage ./android-emulator-sdk { };
}
// lib.optionalAttrs isX86_64Linux {
  dell-openmanage = pkgs.callPackage ./dell-openmanage { };
  dell-suu = pkgs.callPackage ./dell-suu { };
  dell-system-update = pkgs.callPackage ./dell-system-update { };
}
  // lib.optionalAttrs (!isI686) {
  pentest-powershell = pkgs.callPackage ./pentest-powershell { };
  # `pentest-workspace` wraps qemu-img/qemu-nbd, and qemu 11 only supports
  # 64-bit hosts (its meta.platforms require cpu.bits = 64), so its closure
  # cannot exist for i686-linux. Do not advertise the package there. Probing
  # `pkgs.qemu` here is not an option: this module is also applied as an
  # overlay, and forcing another `final` attribute from it recurses.
  pentest-workspace = pkgs.callPackage ./pentest-workspace { };
}
