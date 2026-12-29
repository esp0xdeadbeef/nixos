# Keep nested nixos-containers on the host's build platform under cross builds.
#
# nixpkgs' containers.<name>.config evaluator passes only hostPlatform to the
# inner eval-config, so on a `<host>-cross-x86_64` evaluation the nested
# container systems are instantiated as native aarch64 package sets (thousands
# of foreign-system derivations that would require qemu-user on an x86 builder).
# Pass buildPlatform alongside hostPlatform so the containers are cross-built
# on the same builder as the host itself.
{ inputs
, lib
, ...
}:

let
  nixpkgsSrc = inputs.nixpkgs;
  containersSrc = builtins.readFile "${nixpkgsSrc}/nixos/modules/virtualisation/nixos-containers.nix";
  old = lib.concatStrings [
    "                                nixpkgs =\n"
    "                                  if options.nixpkgs ? hostPlatform then\n"
    "                                    { inherit (host.pkgs.stdenv) hostPlatform; }\n"
    "                                  else\n"
    "                                    { localSystem = host.pkgs.stdenv.hostPlatform; };\n"
  ];
  new = lib.concatStrings [
    "                                nixpkgs =\n"
    "                                  if options.nixpkgs ? buildPlatform then\n"
    "                                    {\n"
    "                                      inherit (host.pkgs.stdenv) hostPlatform buildPlatform;\n"
    "                                      pkgs = host.pkgs;\n"
    "                                    }\n"
    "                                  else if options.nixpkgs ? hostPlatform then\n"
    "                                    { inherit (host.pkgs.stdenv) hostPlatform; }\n"
    "                                  else\n"
    "                                    { localSystem = host.pkgs.stdenv.hostPlatform; };\n"
  ];
  patched = builtins.toFile "nixos-containers-cross-build.nix" (
    if lib.hasInfix old containersSrc then
      builtins.replaceStrings [ old ] [ new ] containersSrc
    else
      throw "container-cross-build: nixos-containers.nix hunk not found; update the patch"
  );
in
{
  disabledModules = [ "virtualisation/nixos-containers.nix" ];
  imports = [ patched ];
}
