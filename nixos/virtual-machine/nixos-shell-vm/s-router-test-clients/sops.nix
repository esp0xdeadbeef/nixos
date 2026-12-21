# Fixture secret for the s-router-test-clients lab clients (network-labs fixture-05).
{ inputs, ... }:
let
  sopsFile = "${inputs.network-labs}/fixtures/protected-test-secrets/fixture-01.yaml";
in
{
  sops.secrets."clients/client-01/identity/mac" = { inherit sopsFile; };
  sops.secrets."clients/client-01/credentials/pppoePassword" = { inherit sopsFile; };
}
