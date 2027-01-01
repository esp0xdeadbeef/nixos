#!/bin/sh
set -u
NIX=/nix/store/2iv3v7c344gajvsxmhk0w9wxddzn37hg-lxc-7.0.0
LXC=$NIX/bin
BASE=/share/CE_CACHEDEV1_DATA/qnap-node/lxc
C=$BASE/s-qnap-node
LOCK=/run/qnap-lxc-supervisor.lock
LOG=$BASE/supervisor.log

if [ "${1:-}" = "--supervise" ]; then
  if ! mkdir "$LOCK" 2>/dev/null; then
    exit 0
  fi
  echo $$ > "$LOCK/pid"
  cleanup() { rm -rf "$LOCK"; }
  trap 'cleanup; exit 0' EXIT INT TERM HUP

  if ! grep -q " /nix " /proc/mounts 2>/dev/null; then
    mkdir -p /nix
    mount --bind /share/CE_CACHEDEV1_DATA/nix /nix || exit 1
  fi
  mkdir -p /usr/local/bin
  ln -sfn /nix/store/x6fds77b8v3ighgdmfxdr0b8dz1000dm-nix-2.35.6/bin/nix /usr/local/bin/nix
  mkdir -p /etc/nix
  cat > /etc/nix/nix.conf <<'NIXCONF'
experimental-features = nix-command flakes
sandbox = false
filter-syscalls = false
build-users-group =
NIXCONF
  mkdir -p /run/current-system/sw/share
  ln -sfn "$NIX/share/lxc" /run/current-system/sw/share/lxc
  echo 1 > /sys/fs/cgroup/cpuset/cgroup.clone_children 2>/dev/null || true
  mkdir -p /run/lxc-cgroup2
  if ! grep -q " /run/lxc-cgroup2 " /proc/mounts 2>/dev/null; then
    mount -t cgroup2 none /run/lxc-cgroup2 || exit 1
  fi
  mkdir -p /run/lxc-cgroup2/lxc/s-qnap-node
  if [ ! -c /run/qnap-node-tun ]; then
    mknod /run/qnap-node-tun c 10 200 2>/dev/null || true
  fi
  chown 1004:100 /run/qnap-node-tun 2>/dev/null || true
  chmod 0666 /run/qnap-node-tun 2>/dev/null || true
  if [ ! -c /run/qnap-node-kmsg ]; then
    mknod /run/qnap-node-kmsg c 1 11 2>/dev/null || true
  fi
  chown 1004:100 /run/qnap-node-kmsg 2>/dev/null || true
  chmod 0666 /run/qnap-node-kmsg 2>/dev/null || true

  {
    echo "$(date) supervisor start pid=$$"
    while :; do
      chown -R 1004:100 /run/lxc-cgroup2/lxc/s-qnap-node 2>/dev/null || true
      if ! "$LXC/lxc-info" -n s-qnap-node -P "$BASE" 2>/dev/null | grep -q '^State:.*RUNNING'; then
        i=0
        while [ ! -e /sys/fs/cgroup/cpuset/cgroup.clone_children ] && [ "$i" -lt 180 ]; do
          sleep 1
          i=$((i + 1))
        done
        echo 1 > /sys/fs/cgroup/cpuset/cgroup.clone_children 2>/dev/null || true
        for d in /sys/fs/cgroup/*/lxc.*s-qnap-node*; do
          [ -d "$d" ] && rmdir "$d" 2>/dev/null || true
        done
        echo "$(date) starting s-qnap-node"
        "$LXC/lxc-start" -n s-qnap-node -P "$BASE" -F >/dev/null 2>&1 || true
        echo "$(date) lxc-start returned"
      fi
      sleep 3
    done
  } >> "$LOG" 2>&1
  exit 0
fi

if [ -e "$LOCK/pid" ]; then
  old=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
    exit 0
  fi
fi
rm -rf "$LOCK"
/bin/setsid "$0" --supervise </dev/null >/dev/null 2>&1 &
exit 0
