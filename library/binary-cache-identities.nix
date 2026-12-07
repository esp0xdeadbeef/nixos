# Binary-cache identities, declared once as data.
#
# Nix trust is per-path SIGNATURE, never per-peer: `require-sigs` (default true)
# makes the receiving daemon check every non-content-addressed path against
# `trusted-public-keys`. A store path a host builds carries its own
# `secret-key-files` signature; a path it merely substituted carries the
# SUBSTITUTER's signature instead. So "the sender is trusted" says nothing
# about a path the sender did not sign.
#
# That distinction is what made the 2026-12-01 s-nodus deploy fail:
#   s-sigma (.16) is a builder s-nodus already trusts under
#   `s-sigma-builder-1`, but the closure it handed over contained a `tzdata`
#   path s-sigma had substituted from cache.numtide.com, signed
#   `niks3.numtide.com-1`. s-nodus did not trust that key, so the copy died
#   with "cannot add path ... because it lacks a signature by a trusted key"
#   even though the sending builder was fully trusted.
#
# The durable fix is not another hand-copied key: it is to declare a cache's
# URL and public key together, ONCE, and derive both sides of every use from
# the same declaration. A substituter you fetch from and a signature you must
# accept are two views of one identity, and they must not be able to drift.
#
# Shape: an attrset of cache name -> { url, publicKey } (publicKey null for a
# cache that only serves content-addressed paths, which need no signature).
# `trusted-public-keys` wants `<name>:<base64>`; that is exactly `publicKey`,
# so no per-cache string surgery is needed -- the name lives inside the value.
let
  caches = {
    # cache.nixos.org is implied by NixOS defaults and listed only so the
    # shape is uniform and a derivable list stays complete.
    nixos = {
      url = "https://cache.nixos.org";
      publicKey = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";
    };

    numtide = {
      url = "https://cache.numtide.com";
      publicKey = "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=";
    };

    cuda = {
      url = "https://cache.nixos-cuda.org";
      publicKey = "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M=";
    };

    # The fleet's own store, served by s-sigma's nix-serve over nebula
    # (profiles/nixos/nix/cache-server.nix, signed with `s-cache-1`).
    #
    # Subscribing to it does not make rebuilds cheap on its own: a path the
    # builder's GC has already collected is gone from here too, because
    # nix-serve serves the live store. Keeping a builder's realisations alive is
    # `remote-builder-server.nix`'s post-build hook; this entry is the client
    # half -- fetch what still exists instead of dispatching it again.
    #
    # The public key was derived from the SOPS-installed secret on s-sigma with
    # `nix key convert-secret-to-public`; only the public half belongs here.
    fleet = {
      url = "http://100.64.0.16:5000";
      publicKey = "s-cache-1:oBfqRJpqBWdXAY+iJMKNeCn9zJhyW6fAKCC/0obLxeM=";
    };
  };
in
{
  # The identity registry itself, as data. Consumers take the caches they need
  # and derive BOTH `extra-substituters` and `extra-trusted-public-keys` from
  # the same entry, so a cache cannot be subscribed without its key (which
  # would substitute nothing) or trusted without being declared (which would
  # accept signatures nobody reviewed).
  inherit caches;

  # Every public key in the registry, de-duplicated. This is the list a host
  # must trust to accept any path the fleet's builders hand over, including
  # the ones those builders substituted rather than built.
  publicKeys = builtins.attrValues (builtins.mapAttrs (_: c: c.publicKey) caches);

  urls = builtins.attrValues (builtins.mapAttrs (_: c: c.url) caches);
}
