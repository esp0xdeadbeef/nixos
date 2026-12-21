# Fixture secret for the s-router-clab lab clients.  The network-labs input
# carries the collapsed fixture as fixture-03.yaml; its active-lab wrapper still
# references the pre-collapse path, so point directly at the tracked fixture.
{ inputs, ... }:
let
  sopsFile = "${inputs.network-labs}/fixtures/protected-test-secrets/fixture-03.yaml";
in
{
  sops.secrets."clients/client-01/identity/mac" = { inherit sopsFile; };
  sops.secrets."clients/client-01/credentials/pppoePassword" = { inherit sopsFile; };
}
