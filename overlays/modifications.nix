{ inputs }: final: prev:
let
  libvirtCredentialInit = final.writeShellScript "virt-secret-init-encryption-workaround" ''
    set -euo pipefail

    key=/var/lib/libvirt/secrets/secrets-encryption-key
    conf=/var/lib/libvirt/secret.conf

    ${final.coreutils}/bin/install -d -m 0700 -o root -g root "$(${final.coreutils}/bin/dirname "$key")"

    if [ -e "$key" ] && [ "$(${final.coreutils}/bin/stat -c %s "$key")" != 32 ]; then
      ${final.coreutils}/bin/mv -f "$key" "$key.invalid-raw-key.$(${final.coreutils}/bin/date +%s)"
    fi

    if [ ! -e "$key" ]; then
      ${final.coreutils}/bin/dd if=/dev/urandom of="$key" bs=32 count=1 status=none
    fi

    ${final.coreutils}/bin/chown root:root "$key"
    ${final.coreutils}/bin/chmod 0400 "$key"

    ${final.coreutils}/bin/printf 'secrets_encryption_key = "%s"\n' "$key" > "$conf.tmp"
    ${final.coreutils}/bin/install -m 0644 -o root -g root "$conf.tmp" "$conf"
    ${final.coreutils}/bin/rm -f "$conf.tmp"
  '';
in
{
  navi = inputs.cheat-sheets.packages.${final.stdenv.hostPlatform.system}.navi;

  xlayoutdisplay =
    let
      expectedVersion = "1.5.1";
      actualVersion = prev.xlayoutdisplay.version or (final.lib.getVersion prev.xlayoutdisplay.name);
    in
    assert final.lib.assertMsg (actualVersion == expectedVersion)
      "xlayoutdisplay overlay expects ${expectedVersion}, got ${actualVersion}; review patches/xlayoutdisplay-max-resolution.patch before updating xlayoutdisplay.";
    prev.xlayoutdisplay.overrideAttrs (old: {
      patches =
        (old.patches or [ ])
        ++ [
          # Keep patches as narrow source dependencies so unrelated repository
          # changes do not force this package to rebuild.
          ../patches/xlayoutdisplay-max-resolution.patch
          ../patches/xlayoutdisplay-display-selectors.patch
        ];
    });

  xlayoutdisplay-selectors = final.writeShellApplication {
    name = "xlayoutdisplay-selectors";
    runtimeInputs = [
      final.gawk
      final.xlayoutdisplay
    ];
    text = ''
      xlayoutdisplay --info | awk '
        /^[^[:space:]].* (active|connected)/ {
          output = $1
          selectors = ""
          for (i = 1; i <= NF; i++) {
            if ($i ~ /^[[:alnum:]]+:[[:alnum:]][[:alnum:]:]*$/ || $i ~ /^edid:[[:xdigit:]]+$/) {
              selectors = selectors " " $i
            }
          }
          if (selectors != "") {
            print output selectors
          }
        }
      '
    '';
  };

  # `pkgs.writers` builds its `check` helpers (e.g. `pythoncheck.sh` for
  # `writePyPy3`/`writePython3`) inside `makeScriptWriter`'s build-time
  # `pkgs.runCommandLocal`, but `scripts.nix` resolves their shebang interpreter
  # out of `pkgs` -- the *host* package set. Under a cross build
  # (`-cross-x86_64` hosts) that is an aarch64 `dash`, which the x86_64 builder
  # then cannot execute:
  #
  #   .../dash-aarch64-unknown-linux-gnu-0.5.13.6/bin/dash:
  #     cannot execute binary file: Exec format error
  #
  # That single failure takes the whole cross system down with it (asciidoc ->
  # fop -> maven-deps -> clevis/luksmeta -> initrd), so no `-cross-x86_64` host
  # builds on 26.11. The patch takes the interpreter from `buildPackages`
  # instead, which is what the surrounding code already does for the tools
  # themselves (`buildPythonPackages.flake8`).
  #
  # Only cross builds are affected, so only cross builds are patched: a native
  # build keeps the untouched `writers` and its binary cache hits.
  #
  # Remove this when nixpkgs fixes it upstream; then delete
  # patches/nixpkgs-writers-build-platform-check.patch too.
  writers =
    prev.writers
    // prev.lib.optionalAttrs (prev.stdenv.buildPlatform != prev.stdenv.hostPlatform) (
      builtins.trace
        "WARNING: local nixpkgs writers cross-build workaround overlay is active; it patches pkgs/build-support/writers/scripts.nix to take the check interpreter from buildPackages. Remove it once nixpkgs fixes the cross pythoncheck.sh 'Exec format error'."
        (import
          (prev.applyPatches {
            name = "writers-scripts-cross-check";
            src = "${prev.path}/pkgs/build-support/writers";
            patches = [ ../patches/nixpkgs-writers-build-platform-check.patch ];
          })
          {
            # The patched `default.nix` takes `callPackages` from scope; it is
            # `prev.callPackages` that supplies it (and the `buildPackages`,
            # `lib`, `pkgs` and `stdenv` the writers file expects).
            inherit (prev) callPackages;
          })
    );

  libvirt =
    builtins.trace
      "WARNING: local libvirt credential workaround overlay is active; remove it once nixpkgs fixes the 26.05 LoadCredentialEncrypted libvirt regression."
      (
        final.runCommand "${prev.libvirt.name}-credential-workaround"
          {
            inherit (prev.libvirt) meta passthru;
            preferLocalBuild = true;
          }
          ''
            ${final.coreutils}/bin/mkdir -p "$out"
            ${final.coreutils}/bin/cp -a ${prev.libvirt}/. "$out/"

            for unit in \
              "$out/lib/systemd/system/libvirtd.service" \
              "$out/lib/systemd/system/virtsecretd.service" \
              "$out/lib/systemd/system/libvirtd.service.d/10-secret.conf" \
              "$out/lib/systemd/system/virtsecretd.service.d/10-secret.conf"
            do
              # 26.11 moved both lines out of the unit files and into the
              # `10-secret.conf` drop-in, so patching only the units left the
              # drop-in's `%d` credential reference in place. systemd then failed
              # the unit with "Failed to set up credentials: Invalid argument"
              # (status=243/CREDENTIALS) -- measured on l-envil, 2026-12-04.
              # Skip drop-ins a given release does not ship.
              [ -f "$unit" ] || continue
              # --replace-warn, not --replace-fail: the overlay is evaluated
              # against two libvirt bases at once, and only one of them still
              # carries the regression.
              #
              #   nixpkgs (nixos-26.05, libvirt 12.2.0): both units carry both
              #     lines, so both substitutions apply.
              #   nixpkgs-unstable (libvirt 12.8.0, e.g. s-tau): upstream fixed
              #     it, so `libvirtd.service` carries neither line while
              #     `virtsecretd.service` still carries both.
              #
              # With --replace-fail the 12.8.0 base aborts the build outright on
              # `libvirtd.service`, even though the second unit on that same base
              # still needs patching. --replace-warn applies the substitution
              # wherever the pattern is present and is a no-op where it is not.
              substituteInPlace "$unit" \
                --replace-warn \
                  'Environment=SECRETS_ENCRYPTION_KEY=%d/secrets-encryption-key' \
                  'Environment=SECRETS_ENCRYPTION_KEY=/var/lib/libvirt/secrets/secrets-encryption-key' \
                --replace-warn \
                  'LoadCredentialEncrypted=secrets-encryption-key:/var/lib/libvirt/secrets/secrets-encryption-key' \
                  ""
            done

            ${final.coreutils}/bin/chmod u+w "$out/lib/systemd/system/virt-secret-init-encryption.service"
            cat > "$out/lib/systemd/system/virt-secret-init-encryption.service" <<EOF
            [Unit]
            Before=virtsecretd.service
            Before=libvirtd.service

            [Service]
            Type=oneshot
            ExecStart=${libvirtCredentialInit}
            EOF
          ''
      );
}
