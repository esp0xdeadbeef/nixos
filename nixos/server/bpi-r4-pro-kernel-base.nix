{ pkgs, ... }:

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
}
