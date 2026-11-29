TLDR this repo was never ment to be public, but someone wanted it so i published it.

# this nixos config is based on the configuration of Misterio77's config

https://github.com/Misterio77/nix-starter-configs


# Import convention

Hosts import explicit profiles and host-local modules by intent. `imports` is
never regenerated from whatever `.nix` files happen to be in a directory.

This used to be optional: `library/imports.nix` provided directory-scanning
helpers (`enabledImports`, `enabledImportsRecursive`) that two call sites still
used, so a module could be active without appearing in any `imports` list. Those
call sites are migrated and nothing in the tree uses the helpers any more. The
file survives only because `flake.nix` re-exports it as the flake's `lib`
output.

Consequences worth knowing:

- Adding a file does nothing until it is listed. That is the point: the list is
  the source of truth and can be read without also knowing which scanner
  touched it.
- Disabling a module is a deletion, or commenting out its line. The old
  `build_` / `disabled_` filename prefixes no longer *do* anything -- nothing
  scans for them. Directories still carrying those names
  (`home-manager/l-esp/configs/build_osep/`,
  `nixos/laptop/l-esp/optional/build_*/`) are simply not imported.

Two places are the registry for shared config, rather than paths a host should
learn:

- `profiles/default.nix` names every NixOS and Home Manager profile.
- `modules/nixos/default.nix` and `modules/home-manager/default.nix` export the
  reusable modules as `outputs.nixosModules.*` / `outputs.homeManagerModules.*`
  for tests, VMs and external flakes.

# Where the work is tracked

- `AGENTS.md` -- the conventions that apply to changes here (formatter, commit
  format, protected paths, the network-layer rules).
- `improvement.md` -- the open work: structural cleanups, the memory-reclaim
  policy, build/cache design, and the items explicitly deferred or blocked.

`flake.nix` is deliberately kept as small as it can be: it discovers hosts and
wires inputs. New behavior belongs in a `default.nix` module or a named profile,
not in the flake.
