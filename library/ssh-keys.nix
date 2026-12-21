# SSH public-key trust registry.
#
# Every checked-in SSH identity lives under
#   ssh-keys/deadbeef/<identity>/<key-id>.pub
# and is declared exactly once in ssh-keys/manifest.json.  The manifest is the
# source of truth for which key material is trusted: `active` is the current
# generation, `pending` is a staged replacement, and `previous` is the grace
# generation kept trusted only until it is deliberately pruned.
#
# Consumers must ask this module for the trust set (`trustedKeysFor`), never
# glob a directory or pick the lexicographically newest file.  A rollover is
# then an explicit edit to the manifest: stage the new key, deploy the expanded
# trust set, verify the new key, promote it, and finally prune the old one.
{ lib, relativeRepo }:
let
  manifestPath = "ssh-keys/manifest.json";
  manifest = builtins.fromJSON (
    builtins.readFile (relativeRepo.sourceModule manifestPath)
  );

  entries = manifest.identities or { };

  entryFor = identity:
    if entries ? ${identity} then entries.${identity}
    else throw "ssh-keys/manifest.json: unknown SSH identity '${identity}'";

  keyPathFor = identity: keyId:
    "ssh-keys/deadbeef/${identity}/${keyId}.pub";

  readKey = identity: keyId:
    lib.fileContents (relativeRepo.sourceModule (keyPathFor identity keyId));

  # Trusted key ids in declaration order: the active generation first, then a
  # staged replacement and/or the grace generation if present.
  keyIdsFor = identity:
    let
      entry = entryFor identity;
    in
    [ entry.active ]
    ++ lib.optional ((entry.pending or null) != null) entry.pending
    ++ lib.optional ((entry.previous or null) != null) entry.previous;

  trustedKeysFor = identity:
    map (keyId: readKey identity keyId) (keyIdsFor identity);

  activeKeyFor = identity: readKey identity (entryFor identity).active;

  trustedKeysForAll = identities:
    lib.concatMap trustedKeysFor identities;
in
{
  inherit manifest;
  identities = entries;
  keyIdsFor = keyIdsFor;
  keyFilesFor = identity: map (keyId: keyPathFor identity keyId) (keyIdsFor identity);
  trustedKeysFor = trustedKeysFor;
  activeKeyFor = activeKeyFor;
  trustedKeysForAll = trustedKeysForAll;
}
