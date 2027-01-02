{ inputs, relativeRepo, ... }:
{
  additions = import ./additions.nix { inherit relativeRepo; };
  modifications = import ./modifications.nix { inherit inputs; };
  unstable-packages = import ./unstable-packages.nix { inherit inputs; };
  python-sphinx-doc-path = import ./python-sphinx-doc-path.nix { };
}
