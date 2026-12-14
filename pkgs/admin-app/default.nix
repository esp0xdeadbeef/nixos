# The admin and client surfaces of the autonomous pentesting service.
#
# One image, one process: the Host header decides whether a request belongs to
# the operator area at `admin.<domain>` or to a client's own area at
# `<32-hex-id>.<domain>`; anything else answers 404.
#
# The image is built here, in the repository that also declares the deployment,
# and imported into the k3s node's containerd by `services.k3s.images` at
# activation. Nothing is pulled from a registry and nothing is applied with
# kubectl: the code that runs and the manifest that runs it are the same commit.
{ lib
, pkgs
, ...
}:
pkgs.dockerTools.buildImage {
  name = "admin-app";
  tag = "latest";

  copyToRoot = pkgs.buildEnv {
    name = "admin-app-root";
    paths = [ pkgs.python3 pkgs.cacert pkgs.coreutils ];
    pathsToLink = [ "/bin" "/lib" "/etc" "/share" ];
  };

  # The application is one file; it is copied into the image's own tree so the
  # container command does not point at a store path with a hash in it.
  extraCommands = ''
    mkdir -p app data
    cp ${./server.py} app/server.py
    chmod 0755 app/server.py
  '';

  config = {
    Cmd = [ "${pkgs.python3}/bin/python3" "/app/server.py" ];
    ExposedPorts."8080/tcp" = { };
    Env = [
      "PYTHONDONTWRITEBYTECODE=1"
      "DATA_DIR=/data"
      "PORT=8080"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
    ];
    Labels = {
      "org.opencontainers.image.title" = "admin-app";
      "org.opencontainers.image.description" =
        "operator and client surfaces of the autonomous pentesting service";
    };
  };
}
