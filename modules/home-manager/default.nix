# Reusable Home Manager modules exported from this flake, mirroring
# `modules/nixos`: hosts, tests and external flakes can consume
# `outputs.homeManagerModules.<name>` instead of a repository-relative path.
#
# Only modules whose entry point actually exists are listed -- several
# `profiles/home-manager/` directories (`desktop/`, `mail/`, `nix/`) have no
# `default.nix`, so their files are exported individually rather than pretending
# the directory is importable.
{ relativeRepo, ... }:

let
  module = relativeRepo.module;
in
{
  agentsAll = import (module "profiles/home-manager/agents-all.nix");
  claudeCode = import (module "profiles/home-manager/claude-code.nix");
  deepseek = import (module "profiles/home-manager/deepseek.nix");
  pi = import (module "profiles/home-manager/pi.nix");
  piModels = import (module "profiles/home-manager/pi-models.nix");

  desktop = {
    windowManager = import (module "profiles/home-manager/desktop/window-manager.nix");
    legcord = import (module "profiles/home-manager/desktop/legcord.nix");
    thunderbird = import (module "profiles/home-manager/desktop/thunderbird.nix");
    tiling = import (module "profiles/home-manager/desktop/tiling");
  };

  desktopI3 = import (module "profiles/home-manager/desktop-i3");
  desktopSway = import (module "profiles/home-manager/desktop-sway");

  githubAccessToken = import (module "profiles/home-manager/nix/github-access-token.nix");

  mail = {
    aerc = import (module "profiles/home-manager/mail/aerc.nix");
    geary = import (module "profiles/home-manager/mail/geary.nix");
  };
}
