# Deterministic fail-closed evaluation checks for the host-as-switch port
# model renderer (switch-port-model.nix). Each negative MUST throw; a negative
# that does not throw fails the check. No VM, no network, no private values.
#
# Run with:
#   nix eval --impure --json --expr 'import ./prod-network/testing/switch-port-model/test-fail-closed.nix'
let
  lib = (builtins.getFlake "nixpkgs").legacyPackages.x86_64-linux.lib;
  model = import ./switch-port-model.nix { inherit lib; };

  base = {
    bridges = {
      "30" = "vlan30";
    };
    vlans = [ 20 30 50 60 90 ];
    trunkBridge = "br-lan-trunk";
    trunkParent = "xp0";
  };

  render = ports: model.renderHostNetwork (base // { inherit ports; });

  # Run one negative; return true when it throws (fail-closed), false if it
  # silently renders.
  # Force both the netdevs and the networks (the access-bridge lookup lives in
  # the networks), so a lazy throw is actually observed.
  forceRender = ports:
    let r = render ports;
    in builtins.deepSeq r null;
  throws = ports: (builtins.tryEval (forceRender ports)).success == false;

  cases = {
    # empty topology: a switch with no ports at all
    empty-topology = throws { };
    # bad PVID: access pvid != untagged
    bad-pvid = throws {
      xp1 = {
        role = "access";
        untagged = 30;
        pvid = 50;
      };
    };
    # trunk with an empty tagged list
    trunk-empty = throws {
      xp0 = {
        role = "trunk";
        tagged = [ ];
        pvid = 1;
      };
    };
    # trunk that also sets untagged (conflicting role)
    trunk-untagged = throws {
      xp0 = {
        role = "trunk";
        tagged = [
          20
          30
        ];
        untagged = 30;
        pvid = 1;
      };
    };
    # orphan bridge: access VLAN with no rendered bridge binding
    orphan-bridge = throws {
      xp1 = {
        role = "access";
        untagged = 60;
        pvid = 60;
      };
    };
    # unknown VLAN: tagged VLAN 999 not in the site VLAN set
    unknown-vlan = throws {
      xp0 = {
        role = "trunk";
        tagged = [
          30
          999
        ];
        pvid = 1;
      };
    };
    # duplicate/conflicting tag: same VLAN twice in the tagged list
    duplicate-tag = throws {
      xp0 = {
        role = "trunk";
        tagged = [
          30
          30
        ];
        pvid = 1;
      };
    };
    # conflicting tag: a VLAN both tagged and untagged on one port
    conflicting-tag = throws {
      xp0 = {
        role = "trunk";
        tagged = [
          30
          50
        ];
        untagged = 30;
        pvid = 30;
      };
    };
    # unknown role
    unknown-role = throws {
      xp1 = {
        role = "hybrid";
      };
    };
    # unused port that carries a VLAN
    unused-has-vlan = throws {
      xp3 = {
        role = "unused";
        untagged = 30;
      };
    };
    # unknown VLAN rejected by the trunk pvid collision rule
    trunk-pvid-collides-tagged = throws {
      xp0 = {
        role = "trunk";
        tagged = [
          20
          30
        ];
        pvid = 20;
      };
    };
  };

  failed = lib.filter (name: !cases.${name}) (builtins.attrNames cases);
in
if failed == [ ] then
  { inherit cases; allThrew = true; }
else
  throw "fail-closed negatives that did not throw: ${builtins.toJSON failed}"
