{ ... }:
{
  # Imported explicitly on purpose; this used to be
  # `self.lib.enabledImports ./.`, which auto-imported every `*/default.nix`
  # that was not `build_*`-prefixed. `build_disable-sleep-suspend-hibernate/`,
  # `build_disko/` and `build_osep/` are deliberately not imported: the prefix
  # documented them as disabled, and the explicit list now says so directly
  # instead of relying on a scanner that treats a leading `build_` as a switch.
  imports = [
    ./osee
  ];
}
