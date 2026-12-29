# Build a k3s image from the www flake's default package. The package closure
# already contains the site source, Python backend runtime, fonts/dictionaries
# and favicon assets; only a tiny shell/entrypoint layer is added here.
{ pkgs }:
{ webPackage, revision }:
let
  rootfs = pkgs.runCommand "k3s-web-rootfs-${revision}" { } ''
    mkdir -p $out/bin $out/tmp $out/var/lib/web/branding
    ln -s ${pkgs.bash}/bin/bash $out/bin/sh
    ln -s ${pkgs.coreutils}/bin/mkdir $out/bin/mkdir
    ln -s ${pkgs.coreutils}/bin/chown $out/bin/chown
    chmod 1777 $out/tmp
  '';
in
let
  imageTag = builtins.substring 0 24 (builtins.hashString "sha256" "${revision}:${rootfs.drvPath}:${webPackage.drvPath}");
in
pkgs.dockerTools.buildLayeredImage {
  name = "k3s-web";
  tag = imageTag;
  contents = [ rootfs webPackage ];
  config = {
    Entrypoint = [ "/bin/webpage" ];
    Cmd = [ ];
    Env = [
      "HOST=0.0.0.0"
      "PORT=8080"
      "WEB_ROOT=webpagina"
      "WEB_SITE_BRANDING_DIR=/var/lib/web/branding"
      "HOME=/tmp"
      "PYTHONDONTWRITEBYTECODE=1"
      "PATH=/bin:${pkgs.coreutils}/bin:${pkgs.bash}/bin:${pkgs.python3}/bin"
    ];
    WorkingDir = "/";
  };
}
