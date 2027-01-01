# Production router VM: build the guest system from the rev-pinned prod
# nixpkgs tree, so a nightly root `nixpkgs` bump cannot move this VM's closure.
{ nixpkgs = "nixpkgs-legacy-prod"; }
