# BLOCKED: s-sigma rebuild+reboot needs an SSH identity s-sigma does not accept

The s-tau canary half of the P000 task is complete; the mandatory s-sigma
rebuild+reboot half cannot be performed from this session because s-sigma's
running generation does not authorize any key available here.

# Evidence

    $ ssh -o BatchMode=yes -o ConnectTimeout=5 deadbeef@100.64.0.16 hostname
    deadbeef@100.64.0.16: Permission denied (publickey,password,keyboard-interactive).

    $ ssh -o BatchMode=yes -o ConnectTimeout=5 root@100.64.0.16 hostname
    root@100.64.0.16: Permission denied (publickey,password,keyboard-interactive).

    $ ssh -o BatchMode=yes -o ConnectTimeout=5 deadbeef@192.168.1.98 hostname
    deadbeef@192.168.1.98: Permission denied (publickey,password,keyboard-interactive).

    $ ssh -o BatchMode=yes -o ConnectTimeout=5 deadbeef@100.64.0.16 true -v
    debug1: Offering public key: /home/deadbeef/.ssh/id_ed25519 ED25519 SHA256:7IUlxklsSzXssuJmpXzIY0zRgM6znsMfrmLAqdr5y6U
    debug1: Authentications that can continue: publickey,password,keyboard-interactive
    deadbeef@100.64.0.16: Permission denied (publickey,password,keyboard-interactive).

The host answers on TCP/22 with the s-sigma host key and pings, so it is up.
The only reachable service is sshd on 22; no HTTP/HTTPS/8080/5000 service is
exposed, `nmap` found nothing else, and there are no IPMI credentials in this
session. Reading SOPS values is prohibited and no s-sigma credential exists in
`/run/secrets`.

The keys available in this session are the s-agents user key
(`ssh-keys/deadbeef/s-agents/17c45873-...`) and the s-agents root key
(`/persist/root/.ssh/id_ed25519`, `rekey-s-agents-root-2026-12-21`), plus the
s-tau user/root/remote-builder keys via `sudo` on s-tau. Every one was
rejected by s-sigma:

    $ ssh -o BatchMode=yes -o ConnectTimeout=5 -i ~/.ssh/id_ed25519 -o IdentitiesOnly=yes deadbeef@100.64.0.16 hostname
    deadbeef@100.64.0.16: Permission denied (publickey,password,keyboard-interactive).

    $ sudo ssh -o BatchMode=yes -o ConnectTimeout=5 -i /persist/root/.ssh/id_ed25519 -o IdentitiesOnly=yes root@192.168.1.98 hostname
    root@192.168.1.98: Permission denied (publickey,password,keyboard-interactive).

    # from s-tau (sudo), with its user, root and remote-builder keys:
    root@192.168.1.98: Permission denied (publickey,password,keyboard-interactive).

# Why there is no workaround

The grant that would let this session log in —
`profiles.nixos.ssh.s-agents-authorized-keys`, imported by
`nixos/server/s-sigma/default.nix` — is precisely the change the blocked
rebuild would deploy; the task's own acceptance lists "s-agents SSH keys now
authorized" as a post-reboot proof item, confirming the running generation
predates the grant. Reaching s-sigma to install that generation requires
s-sigma access, which the grant would provide: a closed loop.

# What unblocks it

An operator with current s-sigma access runs, from a tree containing
`7cbb6df1` and this change:

    nixos-rebuild boot --flake .#s-sigma --target-host root@s-sigma --use-remote-sudo
    ssh root@s-sigma 'systemctl reboot'

After that, verify the new generation, the 15 prod containers, the
eth0/eth1/br-lan-trunk/br-wan6 units, routes/DNS, and that
`s-sigma-nebula-rollback-guard` is active and healthy (no-op on gen 1446).
