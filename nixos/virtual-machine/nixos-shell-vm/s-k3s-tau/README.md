# s-k3s-tau — k3s control plane (guest of s-tau)

Mesh address `100.64.0.21`; the public ingress on `s-delta` forwards 80/443 here.
API is dialled over the mesh only, at `https://100.64.0.21:6443`.

## Two files must exist on the host before the first boot

Both live in the guest's persistent disk on its host, `/persist/vm-persists/s-k3s-tau`,
and both are *seeded*, never generated at boot: the age recipient in `.sops.yaml`
is derived from the first, and the second is what `sops-install-secrets` reads
during activation.

```bash
# 1. SSH host key -- the sops age recipient is derived from this
ssh-keygen -t ed25519 -N '' -C s-k3s-tau-host -f ~/.config/s-k3s-tau/ssh_host_ed25519_key
nix run nixpkgs#ssh-to-age -- -i ~/.config/s-k3s-tau/ssh_host_ed25519_key.pub   # -> .sops.yaml anchor

# 2. age identity for sops-nix. NOT the ssh key: sops-nix reads this exact path,
#    and without it activation fails with
#    "cannot read keyfile '/persist/root/.config/sops/age/keys.txt'"
#    (the guest then comes up with no /run/secrets, so nebula-mesh restarts
#    forever and 100.64.0.21 never appears -- which looks like a k3s fault and
#    is not one).
nix run nixpkgs#ssh-to-age -- -private-key -i ~/.config/s-k3s-tau/ssh_host_ed25519_key \
  > identity.txt
install -d -m700 /persist/vm-persists/s-k3s-tau/root/.config/sops/age
install -m600 identity.txt /persist/vm-persists/s-k3s-tau/root/.config/sops/age/keys.txt
shred -u identity.txt
```

## Checking it

```bash
# from any mesh host
timeout 5 curl -k https://100.64.0.21:6443/version     # 401 Unauthorized == alive
vm-list | grep s-k3s-tau
sudo vm-exec s-k3s-tau sh -c 'ip -br a | grep 100.64; systemctl is-active k3s'
```
