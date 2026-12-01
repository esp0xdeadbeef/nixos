{ relativeRepo, ... }:
let
  # Derive both sides from the single cache-identity registry, so the
  # substituter and the key that verifies it can never drift apart. See
  # library/binary-cache-identities.nix for why that matters.
  identities = import (relativeRepo.sourceModule "library/binary-cache-identities.nix");
in
{
  nix.settings = {
    extra-substituters = [ identities.caches.numtide.url ];
    extra-trusted-public-keys = [ identities.caches.numtide.publicKey ];
  };
}
