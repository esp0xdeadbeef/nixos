# SAT procedure for `s-router-neon-new` on s-sigma

Operator-only. Do not run this automatically or without the operator present.

## Why this must be staged locally on s-sigma

`s-router-neon-new` and `s-router-neon-prod` share the WAN/LAN bridges
(`vmbr1`/`vmbr4`) and the PPPoE uplink on s-sigma. They cannot run at the same
time: two PPPoE sessions on the same uplink make `pppd` flap with
`LCP terminated by peer`.

Stopping `s-router-neon-prod-vm.service` also makes s-sigma lose its internet
path (and therefore its overlay/SSH reachability) during the swap. Never run
"stop prod then start new" from an interactive SSH chain: the connection dies
after the stop and leaves the site with no router and no recovery path. The
stop/start/restore sequence must run on s-sigma itself, with a rollback trap,
and a scheduled reboot as the last-resort failsafe.

There is currently **no out-of-band access** to s-sigma; treat this procedure
as interrupting the NEON site and get explicit operator approval for the
window first.

## Preconditions (all checked before scheduling)

1. `s-router-neon-new` has the intended candidate image:
   `sudo vm-update s-router-neon-new /home/deadbeef/github/nixos`
   and `vm-status s-router-neon-new` shows the expected candidate/current image.
2. `sops` secrets validate:
   `scripts/check-sops-recipients.sh` succeeds, and `prod-network/testing/
   secrets/runtime.yaml` contains the current `s-router-neon-new` anchor key.
3. Current state is understood:
   - `s-router-neon-prod-vm.service` is `active`;
   - `s-router-neon-new-vm.service` is `inactive`;
   - record `vm-status` for both; no other router VM is using `vmbr1`/`vmbr4`.
4. The operator has confirmed no other maintenance/reboot is pending on s-sigma.
5. SAT tools are ready in `~/github/network-site-esp` (`scripts/sat-console.py`,
   `scripts/crawl-iperf-servers.py`); the operator has the SAT commands/rows
   ready before the window starts.

## Window procedure

### 1. Stage the failsafe reboot (do not reboot now)

On s-sigma, schedule a reboot in one hour as the last-resort recovery. On boot
the `eno1` carrier watcher starts `s-router-neon-prod-vm.service` again.

```bash
sudo systemd-run --unit=neon-sat-failsafe-reboot \
  --on-active=3600s --collect /run/current-system/sw/bin/systemctl reboot
```

Record the exact fire time. The whole SAT must fit well inside the window; if
anything goes wrong, do not rely on manual SSH recovery, let the reboot restore
prod.

### 2. Stage the local swap/restore job on s-sigma

Write a local script on s-sigma (for example `/run/neon-sat-swap.sh`) and launch
it in a transient systemd unit or root tmux session on s-sigma. It must own the
whole sequence and always restore prod on failure:

```bash
#!/usr/bin/env bash
set -euo pipefail
restore() {
  systemctl stop s-router-neon-new-vm.service || true
  systemctl start s-router-neon-prod-vm.service || true
}
trap restore EXIT

# 1. stop production router; explicit stop is honoured by the carrier watcher
systemctl stop s-router-neon-prod-vm.service
sleep 8
systemctl is-active --quiet s-router-neon-prod-vm.service && exit 1

# 2. start the candidate with our fixes
systemctl start s-router-neon-new-vm.service

# 3. wait for the manager health gate and the guest
#    (manager promotes on QGA health; wait for TCP/QGA or fixed sleep 240s)
sleep 240

# 4. run the SAT probes here (from s-sigma over QGA/vm-exec, or expose SSH
#    only when s-sigma reachability is restored)
#    e.g. sudo vm-exec s-router-neon-new /run/current-system/sw/bin/bash -c '...'
```

Important: `restore` must run even on error/timeout. The failsafe reboot is not
a substitute for the trap; it is only for loss of s-sigma itself.

Start the staged job only when the operator says go. The SSH connection from
l-esp will drop when prod stops; that is expected.

### 3. Observe from l-esp

After launching the staged job, wait 4 minutes and then poll SSH to
`deadbeef@100.64.0.16` every 10 seconds. Once SSH works, verify s-sigma has
internet (for example a bounded `ping -c1 -W2 1.1.1.1` and a DNS lookup); per the
site topology that also shows the router path is alive. Do not start/stop VMs
from this SSH session; the staged job on s-sigma owns state.

### 4. SAT probes (live, compare with HAT)

Run these inside the running `s-router-neon-new` guest (via QGA `vm-exec`, not
only over SSH, because SSH rides the path under test for egress rows):

1. **Boot/health**: `systemctl is-system-running` = `running`; no failed units;
   all 16 `container@*.service` active; `container@core.service` active (not
   stuck on `ppp0`).
2. **Secrets**: `/run/secrets/{pppoe-username,pppoe-password,
   subnet-ipv6-neon-clients}` readable and `/run/secrets/devices` populated
   (count only; never print values). `dns-provider-forwarders.service` active
   and `/run/secrets/isp-dns` present.
3. **WAN/PPPoE**: `ppp0` up and carrier stable for several minutes (no repeated
   `Link DOWN`/`Link UP` or `LCP terminated by peer`); IPv4 default route and
   IPv6 delegated-prefix/default behavior match the HAT contract (neon has IPv6
   default + public IPv6 egress).
4. **Egress from core and an access client**: IPv4 and IPv6 ping/HTTPS 200
   (suppress printed addresses in evidence), traceroute crossing all modeled
   hops, DNS resolution (unique audit name + public name), NXDOMAIN and denied
   destination negative controls.
5. **DNS stability/load**: DNS queries survive resolver restart/failover;
   optional `dnsperf` cold/warm/sustained if the operator includes it in the
   window.
6. **Throughput (FS-130, operator SAT)**: at least 3 concurrent iperf3 flows per
   direction from core and an access client against distinct capable public
   servers; compare against the 1 Gbit/s neon target. Never print public
   addresses in the transcript.
7. **Garnet/overlay**: `core-vpn-garnet-neon` active and overlay interface up.

### 5. Restore and cleanup

1. Ensure the staged job's trap completed: `s-router-neon-new-vm.service`
   inactive, `s-router-neon-prod-vm.service` active and healthy
   (`nixos-shell-vm-qga-systemd-health` returns 0).
2. Verify SSH to `100.64.0.16` and s-sigma internet work again.
3. Cancel the failsafe reboot timer:
   `sudo systemctl stop neon-sat-failsafe-reboot.timer neon-sat-failsafe-reboot.service`
4. Record the outcome (pass/fail per SAT row, exact failures, timestamps) and
   remove the staged `/run` script.
5. If the operator stops the window early, run the restore steps before
   cancelling the reboot timer.

## Rollback / failure

- Any error in the staged job restores prod via the trap and leaves
  `s-router-neon-new` stopped.
- If s-sigma itself becomes unreachable and the trap cannot run, wait for the
  failsafe reboot: on boot the carrier watcher starts `s-router-neon-prod`.
- If the failsafe reboot does not occur, recovery requires physical/iDRAC
  access (none is currently configured); do not start this procedure without
  accepting that constraint.
