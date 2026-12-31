# s-qnap-node live status (blocker record)

This file is a blocker record: the tracked contract is complete and
verified, but the staged update bundle cannot be consumed because the
`s-qnap-node` container is not running on the shared QTS host and no
host reachable from this job can start it.

Probe on `s-sigma` (`100.64.0.16`, 2026-12-31 07:22 CET):

```text
$ ssh deadbeef@100.64.0.16 'lxc-info -n s-qnap-node -P /share/CE_CACHEDEV1_DATA/qnap-node/lxc'
s-qnap-node doesn't exist
$ ssh deadbeef@100.64.0.16 'ls -la /run/qnap-lxc-supervisor.lock'
ls: cannot access '/run/qnap-lxc-supervisor.lock': No such file or directory
$ ssh deadbeef@100.64.0.16 'ping -c1 -W2 100.64.0.23'
1 packets transmitted, 0 received, 100% packet loss
$ ssh deadbeef@100.64.0.16 'ssh -o BatchMode=yes root@192.168.1.75 id'
root@192.168.1.75: Permission denied (publickey,password,keyboard-interactive)
```

State on the `qnap-node` share:

- `/images/lxd-metadata.tar.xz` (368 B), `/images/lxd.tar.xz` (485257316 B),
  `/updates/lxd-node-update.tar.gz` (705372061 B), no `*.part` leftovers.
- rootfs `sbin/init` -> `hgnhpcrx...-nixos-system-s-qnap-node-lxc-26.11.20261230.02a9f7a/init`,
  profile `system -> system-8-link`.
- `move-cgroup.sh` pins `cpuset.cpus = 0-2` (3 cores) and 28 GiB memory.

Why it cannot be resolved from here: the QTS host (`192.168.1.75`) answers
ping and `:8080`, but this job holds only the `qnap-node` share login on
`s-sigma`; QTS host SSH rejects it, and the QTS filesystem where the
cron watchdog (`/etc/config/crontab`) and the LXC `start-host` hook live is
not mounted on `s-sigma`. The container root maps to uid 1004:100 and
cannot start the host-owned `lxc-start`. The tracked publish/update/3-core/
isolation contract remains verified by `scripts/check-qnap-node-k3s-join.sh`
and `scripts/test-qnap-node-publish-update.sh` (both PASS).
