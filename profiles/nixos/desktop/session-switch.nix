{ pkgs, ... }:
{
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "switch-wm" ''
      set -eu

      if [ "$#" -ne 1 ]; then
        echo "usage: switch-wm i3|sway" >&2
        exit 2
      fi

      case "$1" in
        i3)
          session="none+i3"
          session_type="x11"
          ;;
        sway)
          session="sway"
          session_type="wayland"
          ;;
        *)
          echo "usage: switch-wm i3|sway" >&2
          exit 2
          ;;
      esac

      uid="$(${pkgs.coreutils}/bin/id -u)"
      object="/org/freedesktop/Accounts/User$uid"
      busctl="${pkgs.systemd}/bin/busctl"

      "$busctl" --system call org.freedesktop.Accounts "$object" \
        org.freedesktop.Accounts.User SetSession s "$session" >/dev/null
      "$busctl" --system call org.freedesktop.Accounts "$object" \
        org.freedesktop.Accounts.User SetSessionType s "$session_type" >/dev/null
      if [ "$session_type" = x11 ]; then
        "$busctl" --system call org.freedesktop.Accounts "$object" \
          org.freedesktop.Accounts.User SetXSession s "$session" >/dev/null
      fi

      echo "Next login session set to $1; log out to switch."
    '')
  ];
}
