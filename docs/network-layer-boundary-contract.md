# Network Layer Boundary Contract (FS-173)

`FS-173 Layer Boundary Contract` assigns one boundary to every layer in the
`network-*` chain: the closed input class it accepts, the output it emits, the
upstream reference every emitted object class carries, its minimal valid input,
and the foreign inputs it must reject. The control-plane chain is
`network-compiler -> network-forwarding-model -> network-control-plane-model ->
network-realization-model -> network-realization-schema -> network-renderer-*`,
with `network-labs` consuming the same validated bundle as evidence.

The failure this contract exists for is a layer that "makes it work" locally:
accepting a raw intent where it was promised compiler output, re-deriving a fact
it was denied, or defaulting a missing member instead of failing. Each of those
passes a rendered-output check and violates the model, so the contract is proven
where the input is accepted, not where the output is inspected.

## Owning documents

The controlled tree (`network-codex-agent`) owns the specification:

| Layer | Specification item |
| --- | --- |
| every layer | `GAMP/HDS/FS-173-HDS-010.md` (substrate), `GAMP/SDS/FS-173-HDS-010-SDS-010.md` (architecture and predicate map) |
| compiler | `GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-010.md` |
| forwarding model | `GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-020.md` |
| control-plane model | `GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-030.md` |
| realization model | `GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-040.md` |
| realization schema | `GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-050.md` |
| every `network-renderer-*` | `GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-060.md` |
| labs | `GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-070.md` |

## Focused cases

Each owning repository carries the case named by its service module
specification. The case runs the positive control and every seeded negative in
one execution, and fails when a rejection happens for a reason other than the
named diagnostic.

| Repository | Focused case |
| --- | --- |
| `network-compiler` | `tests/FS-173-HDS-010-SDS-010-SMS-010.sh` |
| `network-forwarding-model` | `tests/FS-173-HDS-010-SDS-010-SMS-020.sh` |
| `network-control-plane-model` | `tests/FS-173-HDS-010-SDS-010-SMS-030.sh` |
| `network-realization-model` | `tests/FS-173-HDS-010-SDS-010-SMS-040.sh` |
| `network-realization-schema` | `tests/FS-173-HDS-010-SDS-010-SMS-050.sh` |
| each `network-renderer-*` | `tests/FS-173-HDS-010-SDS-010-SMS-060.sh` |
| `network-labs` | `tests/FS-173-HDS-010-SDS-010-SMS-070.sh` |

The rejections the cases assert are the layers' own named diagnostics, for
example `E_NFM_INPUT_CLASS` (the forwarding model no longer turns a raw intent
into an empty model), `NR_REQUIRED_AUTHORITY_MISSING` (the realization model
requires the control-plane artifact envelope), `NR_ARTIFACT_DIGEST_MISMATCH`
(a bundle whose content no longer matches its identity), and
`NR_RENDERER_BUNDLE_UNVALIDATED` (a renderer receiving anything but a validated
canonical bundle).

## Presence gate

`scripts/check-network-layer-boundary-tests.sh` verifies that the controlled
specification and every owning repository's case are present and carry the
matching `GAMP-ID`. It is a presence gate, not validation evidence: a case being
present does not make it pass. Run it from this repository with the network
checkouts in the workspace:

```bash
NETWORK_WORKSPACE_ROOT=~/github bash scripts/check-network-layer-boundary-tests.sh
```

Each case is executed by its own repository's runner
(`tests/run-one.sh <case>`), which is the same entrypoint that repository's CI
matrix uses.

## Overlay transport technology independence (FS-465)

FS-465 applies one overlay transport contract to every selected overlay
technology, and its MTU clause requires the source access space to advertise the
path's effective MTU through the IPv4 DHCP interface-MTU option and the IPv6
Router Advertisement AdvLinkMTU option. The control-plane resolver and the
renderer advertisement consumers each carry a focused case:

| Repository | Focused case | Direction |
| --- | --- | --- |
| `network-control-plane-model` | `tests/FS-465-HDS-010-SDS-010-SMS-010.sh` | per-technology MTU source, technology-named contract, ambiguity diagnostic, no default |
| `network-renderer-nixos` | `tests/FS-465-HDS-010-SDS-010-SMS-020.sh` | both advertisement surfaces for `wireguard` and `nebula`, unnamed-source rejection, no default, diagnostic warning |

The Nebula overlay models its tun MTU but not yet a source-prefix selector
equivalent to a provider contract's source CIDRs; that gap is recorded in the
service module specification rather than filled with a default.
