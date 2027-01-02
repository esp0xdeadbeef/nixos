# Temporary vanilla packaging fix for the Python 3.14 documentation build.
#
# CPython's Doc/conf.py sets `html_search_scorer` to
# `tools/static/search_scorer.js`, which is relative to the Doc/ directory in
# CPython's own Makefile.  Nixpkgs' sphinxHook invokes Sphinx from the source
# root, so Sphinx looks for a non-existent top-level `tools/static/...` and
# the vanilla `python3.14-3.14.11-doc` derivation fails.  Patch only that
# path in the generated Python doc derivation; remove this overlay once
# nixpkgs/CPython fixes the sphinxHook invocation or the conf.py path.
{ ... }: final: prev:
let
  patchPythonDoc = python:
    if !(python ? doc) then
      python
    else
      python
      // {
        doc = python.doc.overrideAttrs (old: {
          postPatch =
            let
              existing = old.postPatch or "";
            in
            if prev.lib.hasInfix "Doc/tools/static/search_scorer.js" existing then
              existing
            else
              existing
              + ''
                substituteInPlace Doc/conf.py \
                  --replace-fail 'html_search_scorer = "tools/static/search_scorer.js"' \
                    'html_search_scorer = "Doc/tools/static/search_scorer.js"'
              '';
        });
      };
in
builtins.trace
  "WARNING: local python3 Sphinx docs path workaround is active (CPython Doc/conf.py html_search_scorer runs under Nixpkgs sphinxHook from the source root; patches python3.14-doc to Doc/tools/static/search_scorer.js). Remove this overlay once nixpkgs/CPython fixes the docs build."
  (
    { python3 = patchPythonDoc prev.python3; }
      // prev.lib.optionalAttrs (prev ? python314) {
      python314 = patchPythonDoc prev.python314;
    }
  )
