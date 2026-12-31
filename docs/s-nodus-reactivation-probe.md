# s-nodus reactivation probe (p2-s-nodus-reactivation, 2026-12-31)

Task: close the s-nodus generation drift by validating the `mtk-eth-tso-off`
unit and the current network generation on the board after an approved aarch64
build/deploy window, without running an unapproved switch on the live board and
without touching protected prod-network surfaces.

This file records the probe output that prevents the live validation from being
done in this session. No `nixos-rebuild`, `switch`, `boot` or other apply
command was run against any host.

## Probe: the board is not reachable

```
$ ssh -o BatchMode=yes -o ConnectTimeout=8 deadbeef@100.64.0.18 'hostname; uptime'
ssh: connect to host 100.64.0.18 port 22: Connection timed out
$ echo $?
255

$ ping -c 2 -W 2 100.64.0.18
2 packets transmitted, 0 received, 100% packet loss, time 1023ms

$ timeout 6 bash -c 'echo >/dev/tcp/100.64.0.18/22'
exit status 124 (connect timeout)
```

The same mesh-reachability probe from the other direction:

```
$ ssh -o BatchMode=yes -o ConnectTimeout=8 deadbeef@100.64.0.19 'hostname'
s-agents
$ cat /persist/agent-queue/jobs/p2-s-nodus-reactivation-1798739636/worker.log
[2026-12-31T17:53:56+00:00] starting task p2-s-nodus-reactivation repo nixos
[2026-12-31T17:54:07+00:00] mandatory doc fallback loaded for missing doc(s) in task checkout (nixos@testing): agent-queue/README.md,docs/agent-watchers.md,docs/p0xx-breakglass.md
[2026-12-31T17:54:07+00:00] goal file ... context file ... spec=550ec87fba52a9a141b93335fc79d074b8f65b28fe1098fae0c26b71f8bbe85a
[2026-12-31T17:54:07+00:00] attempt 1/7 level=off translate/segment with model=deepseek-flash
[2026-12-31T17:54:13+00:00] segmented into 1 item(s): s1:off
[2026-12-31T17:54:14+00:00] queued segment s1 wave=1 base=551ee85a85fb
```

`s-agents` itself is up (`hostname` -> `s-agents`, `uptime` load ~5.8), but the
`100.64.0.18` address assigned to s-nodus in this repo (`nixos/server/s-nodus`
reads `nebula-host-crt` = 100.64.0.18 and the README deploys to
`deadbeef@100.64.0.18`) answers neither SSH nor ICMP nor TCP/22. The serial
console host used by `bootproof.sh` (`deadbeef@100.64.0.14`) also times out on
port 22. There is therefore no path from the break-glass box to the board to
collect generation list, unit status or `ethtool -k` output, and no approved
deploy/reload window has been granted by the operator.

Pre-change evidence that exists only in the stale previous job:

```
$ ssh deadbeef@100.64.0.19 'tail /persist/agent-queue/jobs/p2-s-nodus-reactivation-1798585534/worker.log'
[2026-12-29T23:05:49+00:00] task failed: mandatory P0 doc(s) missing from fresh job checkout: docs/p0xx-breakglass.md
```

(that job never reached the board either; its repo commit is
`97fd1d6 chore(agent-queue): consume p2-s-nodus-reactivation`).

## Probe: the aarch64 generation and unit evaluate correctly

From the x86_64 break-glass host, using the cross evaluation documented in
`nixos/server/s-nodus/README.md` (`s-nodus-cross-x86_64`, whose derivations are
all x86_64-linux):

```
$ nix eval --impure --raw .#nixosConfigurations.s-nodus-cross-x86_64.config.systemd.services.mtk-eth-tso-off.serviceConfig.ExecStart
/nix/store/z2cyz833a1d8b428aylpca132mvzr81m-unit-script-mtk-eth-tso-off-start/bin/mtk-eth-tso-off-start

$ nix eval --impure --json --expr 'let f = builtins.getFlake (toString ./.); c = f.nixosConfigurations.s-nodus-cross-x86_64.config; in { timer = c.systemd.timers.mtk-eth-tso-off.timerConfig; wantedBy = c.systemd.services.mtk-eth-tso-off.wantedBy; partOf = c.systemd.services.mtk-eth-tso-off.partOf; }'
{"partOf":["systemd-networkd.service"],"timer":{"OnBootSec":"30s","OnUnitInactiveSec":"5min","Unit":"mtk-eth-tso-off.service"},"wantedBy":["multi-user.target"]}
```

The rendered unit text (`nix eval --impure --raw ...systemd.units."mtk-eth-tso-off.service".unit.text`)
carries the assertions this task is about:

```
[Unit]
After=systemd-networkd.service
Description=Disable TSO/GSO on all MediaTek ethernet MACs
PartOf=systemd-networkd.service

[Service]
... PATH=<systemd>/bin:<ethtool>/bin:<gnugrep>/bin:<gawk>/bin:<coreutils>/bin:<findutils>/bin:<gnused>/bin ...
ExecStart=/nix/store/z2cyz833a1d8b428aylpca132mvzr81m-unit-script-mtk-eth-tso-off-start/bin/mtk-eth-tso-off-start
RemainAfterExit=false
Type=oneshot

[Install]
WantedBy=multi-user.target
```

`RemainAfterExit=false` is what lets the `OnUnitInactiveSec=5min` timer re-run
the script instead of treating every later start as a no-op; the timer unit is
`wantedBy = timers.target` in `nixos/server/s-nodus/network.nix`.

## The drift, from repo history

`nixos/server/s-nodus/network.nix` records the observed live drift in its own
comment: the board ran generation 72, which predates `mtk-eth-tso-off`, while
`ethtool` reported `tx-tcp-segmentation: on`. The unit definition and its
timer exist in the repo and evaluate as shown above, so the remaining step is
the live half: deploy the cross-built generation in an approved window, then
confirm on the board

```
systemctl is-active mtk-eth-tso-off
systemctl status mtk-eth-tso-off.timer
ethtool -k <iface> | grep -E '^(tx-tcp-segmentation|generic-segmentation-offload):'
```

with `tx-tcp-segmentation: off` / `generic-segmentation-offload: off`, and
record the rollback entry (previous generation link and the exact
`nixos-rebuild boot`/`switch` command that returns to it).

## Blocker

The live validation cannot be done from this session:

- the board at `100.64.0.18` is unreachable (SSH/ICMP/TCP all time out), so
  the pre-change generation list, unit status and `ethtool -k` output cannot be
  collected;
- no approved deploy/reload window has been granted, and the goal forbids an
  unapproved switch on the live board;
- the native `nix build` of the aarch64 toplevel cannot complete on this
  x86_64 box (`platform mismatch`, `Required system: 'aarch64-linux'`,
  `Current system: 'x86_64-linux'`); the cross build of
  `.#nixosConfigurations.s-nodus-cross-x86_64.config.system.build.toplevel`
  evaluates but does not build here: it fails at `pythoncheck.sh.drv` with
  `cannot execute binary file: Exec format error` on the aarch64 `dash`, i.e.
  the x86_64 break-glass host has no aarch64 builder/emulator. The cross
  build needs a real aarch64 builder (s-sigma/s-tau), which is outside an
  unapproved window.

Once the board is reachable and an operator-approved window exists, run the
`scripts/deploy-cross.sh boot .#s-nodus-cross-x86_64 --target-host
deadbeef@100.64.0.18 --sudo` (or `nixos-rebuild boot` with `--no-reexec`) and
repeat the live probes above.
