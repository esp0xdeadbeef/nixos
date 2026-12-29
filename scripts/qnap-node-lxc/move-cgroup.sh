#!/bin/sh
{
  echo "hook name=$LXC_NAME pid=$LXC_PID args=$*"
  if [ -n "$LXC_PID" ]; then
    echo "$LXC_PID" > /run/lxc-cgroup2/lxc/s-qnap-node/cgroup.procs && echo moved || echo movefail
  fi
  C=/sys/fs/cgroup
  P=/sys/fs/cgroup/cpuset/lxc.payload.s-qnap-node
  M=/sys/fs/cgroup/memory/lxc.payload.s-qnap-node
  [ -d "$P" ] && echo 0-2 > "$P/cpuset.cpus" 2>/dev/null || true
  [ -d "$P" ] && echo 0 > "$P/cpuset.mems" 2>/dev/null || true
  [ -d "$M" ] && echo 30064771072 > "$M/memory.limit_in_bytes" 2>/dev/null || true
  [ -d "$M" ] && echo 30064771072 > "$M/memory.memsw.limit_in_bytes" 2>/dev/null || true
} >> /share/CE_CACHEDEV1_DATA/qnap-node/lxc/s-qnap-node/hook.log 2>&1
