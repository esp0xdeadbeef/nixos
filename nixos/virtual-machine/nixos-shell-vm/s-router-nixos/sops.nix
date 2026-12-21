# Fixture secret for the s-router-nixos lab clients (network-labs fixture-04).
{ inputs, ... }:
let
  sopsFile = "${inputs.network-labs}/fixtures/protected-test-secrets/fixture-04.yaml";
in
{
  sops.secrets."clients/client-01/identity/mac" = { inherit sopsFile; };
  sops.secrets."clients/client-01/credentials/pppoePassword" = { inherit sopsFile; };
}
