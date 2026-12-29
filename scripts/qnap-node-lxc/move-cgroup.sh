#!/bin/sh
{
  echo "hook name=$LXC_NAME pid=$LXC_PID args=$*"
  if [ -n "$LXC_PID" ]; then
    echo "$LXC_PID" > /run/lxc-cgroup2/lxc/s-qnap-node/cgroup.procs && echo moved || echo movefail
  fi
  P=/sys/fs/cgroup/cpuset/lxc.payload.s-qnap-node
  if [ -d /sys/fs/cgroup/cpuset ]; then
    mkdir -p "$P"
    echo 0-2 > "$P/cpuset.cpus" 2>/dev/null || true
    echo 0 > "$P/cpuset.mems" 2>/dev/null || true
    [ -n "$LXC_PID" ] && echo "$LXC_PID" > "$P/cgroup.procs" 2>/dev/null || true
  fi
  M=/sys/fs/cgroup/memory/lxc.payload.s-qnap-node
  [ -d "$M" ] && echo 30064771072 > "$M/memory.limit_in_bytes" 2>/dev/null || true
  [ -d "$M" ] && echo 30064771072 > "$M/memory.memsw.limit_in_bytes" 2>/dev/null || true
} >> /share/CE_CACHEDEV1_DATA/qnap-node/lxc/s-qnap-node/hook.log 2>&1
