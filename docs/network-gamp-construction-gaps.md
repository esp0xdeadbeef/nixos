# Network GAMP Construction Gaps Behind the URS/FS Boundary Edits

This records why the two URS/FS commits
(`6ffc293e` layer boundaries, `cc836cb6` unimplementable clauses) can be given
tests for only part of their new obligation in a test-and-spec lane.

Covered by focused cases, implemented and green:

- `FS-173` layer boundary contracts: one case per layer in
  `network-compiler`, `network-forwarding-model`,
  `network-control-plane-model`, `network-realization-model`,
  `network-realization-schema`, the six `network-renderer-*` repositories, and
  `network-labs`.
- `FS-465` overlay transport technology independence: the control-plane MTU
  resolver and the renderer advertisement consumer.

The clauses below are new *behaviour*, not a restatement of behaviour that
exists. A test written against the current tree would either assert the
opposite of the requirement or be red. Each needs its construction unit before
its focused case exists.

## FS-330 Stable Client Address Identity (new sources)

The clause now permits a declared stable identity source that may be a MAC
address, a DHCP client identifier, or an 802.1X identity, and says a randomized
identity is a new identity unless explicitly bound.

Evidence the non-MAC sources are absent: the only identity source machinery is
MAC-specific —
`network-control-plane-model/src/cpm/Unit/access-advertisements/reservations.nix:549`
calls `requireMacSourceClassification`; no `clientIdentifier`, `802.1X`, or
`identitySource` union exists in `network-compiler/lib` or
`network-control-plane-model/src`.

Construction needed: a modeled identity-source union in intent/inventory, its
normalization and classification, the randomized-identity binding rule, and the
reservation join. Then the existing FS-330 SMS chain must be updated: it still
says "complete MAC address" as the only source.

## FS-180 Modeled Allow Tuple (ports are not tuple members)

The clause now says the tuple shall not enumerate ports, and that ports and
protocols are properties of the named service or traffic class.

Evidence: `network-compiler/lib/correctness/policy/relations.nix:88` sets
`match = trafficType.match`; no relation path derives ports from the named
service, and a relation-supplied `ports` field is neither used nor rejected.

Construction needed: derive the match from the named service's payload, reject a
relation that restates ports (duplicate writer, FS-172), and update the
FS-180 SMS chain, which still treats protocol and port as intent-supplied tuple
members.

## FS-300 Source-Scope Validation (external and untrusted classes)

The clause now scopes validation to modeled ingress boundaries and requires exit
and public-ingress surfaces to classify other external sources as the modeled
external or untrusted class, rejecting only modeled-prefix claims and
bogon/martian sources.

Evidence: no bogon, martian, or untrusted-source classifier exists in
`network-control-plane-model/src`; the only `spoofing` facts are the FS-305
virtual-adapter authority records.

Construction needed: the external/untrusted source class in the model, the
bogon/martian rejection set, and the boundary-specific rule. Then the FS-300
SMS chain can state which boundary applies which class.

## FS-540 Recursive DNS Relationship Binding (external resolver exception)

The clause now permits one binding: an external resolver identity's concrete
address may come from a runtime or protected-inventory fact bound to the modeled
resolver identity with provenance, without creating DNS policy or fallback
authority.

Evidence: `network-control-plane-model/src` has no external-resolver binding,
no `externalResolver` fact, and no protected-resolver provenance path.

Construction needed: the modeled external resolver identity, its protected
address binding with provenance, and the guard that the binding creates no
policy or fallback authority.

## FS-370 Exit Scope and Prefix Binding (public prefix on a non-owning scope)

The clause now forbids assigning a public prefix to a transit hop, selector,
policy point, or other non-owning scope to make a validation fixture pass.

Evidence: no check for a public prefix on a transit hop, selector, or policy
point exists in `network-compiler/lib` or `network-control-plane-model/src`.

Construction needed: the owning-scope classification for a public prefix and
the fail-closed check when a non-owning scope carries one.

## FS-530 and FS-260 (default tenant DNS advertisement; management link shape)

The FS-530 clause now states the tenant access DNS service is the default
advertised resolver, and the URS Default Site Fabric clause now states a
management, underlay, or inter-site link terminating at a core or access scope
is a VLAN, subinterface, or virtual adapter on one of the two host-facing
interfaces, never a third host-facing interface.

Evidence: the published resolver advertisement exists as modeled data, but no
case asserts the default selection; the host-facing interface pair is checked by
FS-255/FS-265, and no case covers the new management-link-on-existing-interface
shape.

Construction needed for the second clause: the model must expose the
management link's host interface binding for a check. The first clause can be
covered by a focused case once the default selection is stated in the FS-530
SMS chain.

## Inherited reds unrelated to these clauses

`FS-981` citation-debt baselines in `network-realization-model`,
`network-renderer-nixos`, `network-renderer-wireguard`, and `network-labs`, and
the `canonicalFirewallRules` / `canonicalPolicyRules` drift (the schema
declares two collections the pinned producer does not publish,
`FS-167-HDS-010-SDS-010-SMS-010`) come from concurrently landed lanes and are
tracked separately.
