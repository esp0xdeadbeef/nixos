{
  description = "esp0xdeadbeef nix config";

  inputs = {
    nixpkgs-unstable = {
      url = "github:nixos/nixpkgs/nixos-unstable";
    };

    nixpkgs = {
      url = "github:nixos/nixpkgs/nixos-26.11";
    };

    # Frozen nixpkgs trees for the per-site production router VMs.  Selected
    # per host through `<host>/nixpkgs.nix`; neon, cobalt and legacy each have
    # their own pin so a bump for one site cannot move another site's image.
    nixpkgs-neon-prod = {
      url = "github:nixos/nixpkgs/ff8c1669a92f2e940794464130164ea73ed8c9a6";
    };

    nixpkgs-cobalt-prod = {
      url = "github:nixos/nixpkgs/ff8c1669a92f2e940794464130164ea73ed8c9a6";
    };

    nixpkgs-legacy-prod = {
      url = "github:nixos/nixpkgs/ff8c1669a92f2e940794464130164ea73ed8c9a6";
    };


    # Pinned Rust toolchain for the out-of-tree nvdriver kernel module
    # (needs 1.100.0 with the bare-metal x86_64-unknown-none target).
    rust-overlay = {
      url = "github:oxalica/rust-overlay/5c68049ceaec8a437a9b51c325e2f6fd40dedd94";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # The network compilers/models carry a second nixpkgs input named
    # `nixpkgs-network`.  Pin it for the production stacks so it cannot follow
    # a mutable branch through the root lock.
    nixpkgs-network-neon-prod = {
      url = "github:nixos/nixpkgs/ac56c456ebe4901c561d3ebf1c98fbd970aea753";
    };

    nixpkgs-network-cobalt-prod = {
      url = "github:nixos/nixpkgs/ac56c456ebe4901c561d3ebf1c98fbd970aea753";
    };

    nixpkgs-network-legacy-prod = {
      url = "github:nixos/nixpkgs/ac56c456ebe4901c561d3ebf1c98fbd970aea753";
    };


    nixos-router-vpn-gateway = {
      url = "github:esp0xdeadbeef/nixos-router-vpn-gateway";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # The wardriving SSID wordlist used to derive plausible, boring Wi-Fi
    # SSIDs from a SOPS seed is vendored at
    # library/01-general/network/ssids.txt and read via relativeRepo, so it
    # tracks this repository rather than a removed upstream capture.

    nixos-mailserver = {
      url = "gitlab:simple-nixos-mailserver/nixos-mailserver/nixos-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Network control-plane / renderer graph.
    # network-labs is only used by s-router-nixos, which reads its lab
    # intent/inventory from the network-labs repo's active-lab directory.
    # All other network-* inputs are pinned directly here (tracking main),
    # so `nix flake update` moves them to the latest main without going
    # through network-labs.
    network-labs = {
      url = "github:esp0xdeadbeef/network-labs";
    };

    network-compiler = {
      url = "github:esp0xdeadbeef/network-compiler";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-labs.follows = "network-labs";
    };

    network-forwarding-model = {
      url = "github:esp0xdeadbeef/network-forwarding-model";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-compiler.follows = "network-compiler";
      inputs.network-labs.follows = "network-labs";
    };

    network-control-plane-model = {
      url = "github:esp0xdeadbeef/network-control-plane-model";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-forwarding-model.follows = "network-forwarding-model";
      inputs.network-labs.follows = "network-labs";
    };

    network-realization-schema = {
      url = "github:esp0xdeadbeef/network-realization-schema";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    network-realization-model = {
      url = "github:esp0xdeadbeef/network-realization-model";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-realization-schema.follows = "network-realization-schema";
    };

    network-renderer-nixos = {
      url = "github:esp0xdeadbeef/network-renderer-nixos";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-control-plane-model.follows = "network-control-plane-model";
      inputs.network-forwarding-model.follows = "network-forwarding-model";
      inputs.network-realization-model.follows = "network-realization-model";
      inputs.network-labs.follows = "network-labs";
    };

    # Testing-chain WireGuard renderer, bound to the *main* realization model.
    #
    # Consumers on a per-site prod chain must NOT inherit this default: their
    # realization model is the matching *-neon-prod / *-cobalt-prod input, and
    # a bundle stamped by the main model fails the prod model's release check
    # closed with `NR_RENDERER_BUNDLE_UNVALIDATED`. Use the per-site renderer
    # pins below for those.
    network-renderer-wireguard = {
      url = "github:esp0xdeadbeef/network-renderer-wireguard";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-control-plane-model.follows = "network-control-plane-model";
      inputs.network-realization-model.follows = "network-realization-model";
    };

    network-renderer-nebula = {
      url = "github:esp0xdeadbeef/network-renderer-nebula";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-control-plane-model.follows = "network-control-plane-model";
      inputs.network-realization-model.follows = "network-realization-model";
      inputs.network-labs.follows = "network-labs";
    };

    network-renderer-access-endpoint-nixos = {
      url = "github:esp0xdeadbeef/network-renderer-access-endpoint-nixos";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-control-plane-model.follows = "network-control-plane-model";
      inputs.network-realization-model.follows = "network-realization-model";
      inputs.network-labs.follows = "network-labs";
    };

    # Per-site pinned production stacks (never advanced by `nix flake update`).
    # Neon and cobalt prod pins are separate so a cobalt pin bump cannot move
    # neon-prod (the 2026-12-29 shared-pin incident). Legacy keeps its own pins.

    # NEON production stack.
    network-labs-neon-prod = {
      url = "github:esp0xdeadbeef/network-labs/376614f36eecb976bb59081f5fe1610babf2b5c1";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-compiler.follows = "network-compiler-neon-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-neon-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-neon-prod";
      inputs.network-realization-model.follows = "network-realization-model-neon-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-neon-prod";
      inputs.network-renderer-access-endpoint-nixos.follows = "network-renderer-access-endpoint-nixos-neon-prod";
      inputs.network-renderer-containerlab-linux-backend.follows = "network-renderer-containerlab-linux-backend-neon-prod";
      inputs.network-renderer-nebula.follows = "network-renderer-nebula-neon-prod";
      inputs.network-renderer-nixos.follows = "network-renderer-nixos-neon-prod";
      inputs.network-renderer-openconfig.follows = "network-renderer-openconfig-neon-prod";
      inputs.network-renderer-wireguard.follows = "network-renderer-wireguard-neon-prod";
      inputs.nixos-network-compiler.follows = "nixos-network-compiler-neon-prod";
    };

    network-labs-neon-prod-renderer = {
      url = "github:esp0xdeadbeef/network-labs/376614f36eecb976bb59081f5fe1610babf2b5c1";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-compiler.follows = "network-compiler-neon-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-neon-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-neon-prod";
      inputs.network-realization-model.follows = "network-realization-model-neon-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-neon-prod";
      inputs.network-renderer-access-endpoint-nixos.follows = "network-renderer-access-endpoint-nixos-neon-prod";
      inputs.network-renderer-containerlab-linux-backend.follows = "network-renderer-containerlab-linux-backend-neon-prod";
      inputs.network-renderer-nebula.follows = "network-renderer-nebula-neon-prod";
      inputs.network-renderer-nixos.follows = "network-renderer-nixos-neon-prod";
      inputs.network-renderer-openconfig.follows = "network-renderer-openconfig-neon-prod";
      inputs.network-renderer-wireguard.follows = "network-renderer-wireguard-neon-prod";
      inputs.nixos-network-compiler.follows = "nixos-network-compiler-neon-prod";
    };

    network-compiler-neon-prod = {
      url = "github:esp0xdeadbeef/network-compiler/e9907209a790fe87a9fbe447c158f60e08ac175d";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.nixpkgs-network.follows = "nixpkgs-network-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod";
    };

    network-forwarding-model-neon-prod = {
      url = "github:esp0xdeadbeef/network-forwarding-model/a86b4f60815e3488786d0bbb3e103698ef9f431c";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.nixpkgs-network.follows = "nixpkgs-network-neon-prod";
      inputs.network-compiler.follows = "network-compiler-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod";
    };

    network-control-plane-model-neon-prod = {
      url = "github:esp0xdeadbeef/network-control-plane-model/b29d872e724660c42dec5b98a38dc5b658777b5f";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.nixpkgs-network.follows = "nixpkgs-network-neon-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod";
    };

    network-realization-schema-neon-prod = {
      url = "github:esp0xdeadbeef/network-realization-schema/782509c1c35c6319b0fd5a39d6658fe27a91aba3";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
    };

    network-realization-model-neon-prod = {
      url = "github:esp0xdeadbeef/network-realization-model/a97b1a0b81796537133d3086ae77fef3084db863";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-neon-prod";
    };

    nixos-network-compiler-neon-prod = {
      url = "github:esp0xdeadbeef/nixos-network-compiler/e9907209a790fe87a9fbe447c158f60e08ac175d";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.nixpkgs-network.follows = "nixpkgs-network-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod";
    };

    network-renderer-access-endpoint-nixos-neon-prod = {
      url = "github:esp0xdeadbeef/network-renderer-access-endpoint-nixos/4675ba8f151575332a3423a91386be11e4f9ef42";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-neon-prod";
      inputs.network-realization-model.follows = "network-realization-model-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod";
    };

    network-renderer-containerlab-linux-backend-neon-prod = {
      url = "github:esp0xdeadbeef/network-renderer-containerlab-linux-backend/cc1375ff5b7c7658818cfed59e29ea692cd4d243";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-neon-prod";
      inputs.network-realization-model.follows = "network-realization-model-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod";
    };

    network-renderer-openconfig-neon-prod = {
      url = "github:esp0xdeadbeef/network-renderer-openconfig/8cac9410656e217d1ba7459a7fd2df079ec50752";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-neon-prod";
      inputs.network-realization-model.follows = "network-realization-model-neon-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod";
      inputs.openconfig.follows = "openconfig-public-neon-prod";
    };

    openconfig-public-neon-prod = {
      url = "github:openconfig/public/9e074506c24efeffd1af544f3783f9bd1a803e3a";
      flake = false;
    };

    network-renderer-nixos-neon-prod = {
      url = "github:esp0xdeadbeef/network-renderer-nixos/c8556986b2f7add2153dffda1e5f5119303286f5";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-compiler.follows = "network-compiler-neon-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-neon-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-neon-prod";
      inputs.network-realization-model.follows = "network-realization-model-neon-prod";
      inputs.nixos-network-compiler.follows = "nixos-network-compiler-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod-renderer";
    };

    network-renderer-nebula-neon-prod = {
      url = "github:esp0xdeadbeef/network-renderer-nebula/4013bc1573773377e07e69961d3078c3d9dd7e98";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-neon-prod";
      inputs.network-realization-model.follows = "network-realization-model-neon-prod";
      inputs.network-labs.follows = "network-labs-neon-prod-renderer";
    };

    network-renderer-wireguard-neon-prod = {
      url = "github:esp0xdeadbeef/network-renderer-wireguard/6b583f554598d7d1567fc7776e13184eccb51ea2";
      inputs.nixpkgs.follows = "nixpkgs-neon-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-neon-prod";
      inputs.network-realization-model.follows = "network-realization-model-neon-prod";
    };



    # COBALT production stack (matches the pins running on s-nodus).

    network-labs-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-labs/0fcf19b2202b4cbcc859d3ae5d21e22fe7e67be3";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-compiler.follows = "network-compiler-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-cobalt-prod";
      inputs.network-realization-model.follows = "network-realization-model-cobalt-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-cobalt-prod";
      inputs.network-renderer-access-endpoint-nixos.follows = "network-renderer-access-endpoint-nixos-cobalt-prod";
      inputs.network-renderer-containerlab-linux-backend.follows = "network-renderer-containerlab-linux-backend-cobalt-prod";
      inputs.network-renderer-nebula.follows = "network-renderer-nebula-cobalt-prod";
      inputs.network-renderer-nixos.follows = "network-renderer-nixos-cobalt-prod";
      inputs.network-renderer-openconfig.follows = "network-renderer-openconfig-cobalt-prod";
      inputs.network-renderer-wireguard.follows = "network-renderer-wireguard-cobalt-prod";
      inputs.nixos-network-compiler.follows = "nixos-network-compiler-cobalt-prod";
    };


    network-labs-cobalt-prod-renderer = {
      url = "github:esp0xdeadbeef/network-labs/0fcf19b2202b4cbcc859d3ae5d21e22fe7e67be3";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-compiler.follows = "network-compiler-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-cobalt-prod";
      inputs.network-realization-model.follows = "network-realization-model-cobalt-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-cobalt-prod";
      inputs.network-renderer-access-endpoint-nixos.follows = "network-renderer-access-endpoint-nixos-cobalt-prod";
      inputs.network-renderer-containerlab-linux-backend.follows = "network-renderer-containerlab-linux-backend-cobalt-prod";
      inputs.network-renderer-nebula.follows = "network-renderer-nebula-cobalt-prod";
      inputs.network-renderer-nixos.follows = "network-renderer-nixos-cobalt-prod";
      inputs.network-renderer-openconfig.follows = "network-renderer-openconfig-cobalt-prod";
      inputs.network-renderer-wireguard.follows = "network-renderer-wireguard-cobalt-prod";
      inputs.nixos-network-compiler.follows = "nixos-network-compiler-cobalt-prod";
    };


    network-compiler-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-compiler/9d764ce8af38956d7e4e5d6e8e27c0780e7e80ac";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
    };


    network-forwarding-model-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-forwarding-model/5707e3e55c2bc2000e1e7d82d487f08999f4eb41";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-compiler.follows = "network-compiler-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
    };


    network-control-plane-model-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-control-plane-model/bb076194c035e6cd38ed2e64b658851308873d46";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
    };


    network-realization-schema-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-realization-schema/12dc82b80614fc1d3f7ef7f17cf8958e1291f304";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      # Producer inputs exist for the schema's audit tests; pin them to the
      # prod nodes so `nix flake update` cannot drag mutable revisions in.
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
    };


    network-realization-model-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-realization-model/d601823e742ddc25a2c2753de3ce7268988e65f0";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
    };


    nixos-network-compiler-cobalt-prod = {
      url = "github:esp0xdeadbeef/nixos-network-compiler/ead1f95868992c5a197e002b92281cdcc02e4eae";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
    };


    network-renderer-access-endpoint-nixos-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-renderer-access-endpoint-nixos/0d8b8b9056afa37f3b2f981669079d92c4768696";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-realization-model.follows = "network-realization-model-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
    };


    network-renderer-containerlab-linux-backend-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-renderer-containerlab-linux-backend/5151b1e73bca3d12863944b22e97e250032cdbca";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-realization-model.follows = "network-realization-model-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
    };


    network-renderer-openconfig-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-renderer-openconfig/181c89db12b3b14a55403e6ee969183caff399ad";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-realization-model.follows = "network-realization-model-cobalt-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod";
      inputs.openconfig.follows = "openconfig-public-cobalt-prod";
    };


    openconfig-public-cobalt-prod = {
      url = "github:openconfig/public/9e074506c24efeffd1af544f3783f9bd1a803e3a";
      flake = false;
    };


    network-renderer-nixos-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-renderer-nixos/70567113f56102d3c75a8b1c5360099266c3423a";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-compiler.follows = "network-compiler-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-cobalt-prod";
      inputs.network-realization-model.follows = "network-realization-model-cobalt-prod";
      inputs.nixos-network-compiler.follows = "nixos-network-compiler-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod-renderer";
    };


    network-renderer-nebula-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-renderer-nebula/ec38af6b90a0ee6df1ac1bbfcf68e49baa19480d";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-realization-model.follows = "network-realization-model-cobalt-prod";
      inputs.network-labs.follows = "network-labs-cobalt-prod-renderer";
    };


    network-renderer-wireguard-cobalt-prod = {
      url = "github:esp0xdeadbeef/network-renderer-wireguard/ec49795caf7ff4b9133d1650effc8935f8d648fa";
      inputs.nixpkgs.follows = "nixpkgs-cobalt-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-cobalt-prod";
      inputs.network-realization-model.follows = "network-realization-model-cobalt-prod";
    };


    # Frozen legacy production stack: the previous production render
    # (prod-network/current), retained as s-router-legacy-prod.
    network-labs-legacy-prod = {
      url = "github:esp0xdeadbeef/network-labs/11ac8629278d255dcc0c353858a75bf59e918bd3";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.network-compiler.follows = "network-compiler-legacy-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-legacy-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-legacy-prod";
      inputs.network-realization-model.follows = "network-realization-model-legacy-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-legacy-prod";
      inputs.network-renderer-access-endpoint-nixos.follows = "network-renderer-access-endpoint-nixos-legacy-prod";
      inputs.network-renderer-containerlab-linux-backend.follows = "network-renderer-containerlab-linux-backend-legacy-prod";
      inputs.network-renderer-nebula.follows = "network-renderer-nebula-legacy-prod";
      inputs.network-renderer-nixos.follows = "network-renderer-nixos-legacy-prod";
      inputs.network-renderer-openconfig.follows = "network-renderer-openconfig-legacy-prod";
      inputs.network-renderer-wireguard.follows = "network-renderer-wireguard-legacy-prod";
      inputs.nixos-network-compiler.follows = "nixos-network-compiler-legacy-prod";
    };

    network-compiler-legacy-prod = {
      url = "github:esp0xdeadbeef/network-compiler/f4c7cbb1b0dd0ae68baf52958e9b0d1266ee52e5";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.nixpkgs-network.follows = "nixpkgs-network-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
    };

    network-forwarding-model-legacy-prod = {
      url = "github:esp0xdeadbeef/network-forwarding-model/5f6a6cd12a68650fc9fb920981ecf0d2f5dd8f73";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.nixpkgs-network.follows = "nixpkgs-network-legacy-prod";
      inputs.network-compiler.follows = "network-compiler-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
    };

    network-control-plane-model-legacy-prod = {
      url = "github:esp0xdeadbeef/network-control-plane-model/5f32cfe04b25e1619a12cd24365ac9165a648c8c";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.nixpkgs-network.follows = "nixpkgs-network-legacy-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
    };

    network-realization-schema-legacy-prod = {
      url = "github:esp0xdeadbeef/network-realization-schema/782509c1c35c6319b0fd5a39d6658fe27a91aba3";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
    };

    network-realization-model-legacy-prod = {
      url = "github:esp0xdeadbeef/network-realization-model/a97b1a0b81796537133d3086ae77fef3084db863";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-legacy-prod";
    };

    nixos-network-compiler-legacy-prod = {
      url = "github:esp0xdeadbeef/nixos-network-compiler/f4c7cbb1b0dd0ae68baf52958e9b0d1266ee52e5";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.nixpkgs-network.follows = "nixpkgs-network-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
    };

    network-renderer-access-endpoint-nixos-legacy-prod = {
      url = "github:esp0xdeadbeef/network-renderer-access-endpoint-nixos/4675ba8f151575332a3423a91386be11e4f9ef42";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-legacy-prod";
      inputs.network-realization-model.follows = "network-realization-model-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
    };

    network-renderer-containerlab-linux-backend-legacy-prod = {
      url = "github:esp0xdeadbeef/network-renderer-containerlab-linux-backend/cc1375ff5b7c7658818cfed59e29ea692cd4d243";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-legacy-prod";
      inputs.network-realization-model.follows = "network-realization-model-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
    };

    network-renderer-openconfig-legacy-prod = {
      url = "github:esp0xdeadbeef/network-renderer-openconfig/8cac9410656e217d1ba7459a7fd2df079ec50752";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-legacy-prod";
      inputs.network-realization-model.follows = "network-realization-model-legacy-prod";
      inputs.network-realization-schema.follows = "network-realization-schema-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
      inputs.openconfig.follows = "openconfig-public-legacy-prod";
    };

    openconfig-public-legacy-prod = {
      url = "github:openconfig/public/9e074506c24efeffd1af544f3783f9bd1a803e3a";
      flake = false;
    };

    network-renderer-nixos-legacy-prod = {
      url = "github:esp0xdeadbeef/network-renderer-nixos/d78c529e95127bef2b19f990c1dd6faadc22f3e5";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-legacy-prod";
      inputs.network-forwarding-model.follows = "network-forwarding-model-legacy-prod";
      inputs.network-realization-model.follows = "network-realization-model-legacy-prod";
      # The renderer has TWO compiler inputs (network-compiler and
      # nixos-network-compiler); wiring only one left `network-compiler`
      # resolving through the renderer's own `network-labs` to the testing
      # branch, so the frozen legacy-prod render came out of a compiler from a
      # later generation than the rest of the legacy-prod stack.
      inputs.network-compiler.follows = "network-compiler-legacy-prod";
      inputs.nixos-network-compiler.follows = "nixos-network-compiler-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
    };

    network-renderer-nebula-legacy-prod = {
      url = "github:esp0xdeadbeef/network-renderer-nebula/4013bc1573773377e07e69961d3078c3d9dd7e98";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-legacy-prod";
      inputs.network-realization-model.follows = "network-realization-model-legacy-prod";
      inputs.network-labs.follows = "network-labs-legacy-prod";
    };

    network-renderer-wireguard-legacy-prod = {
      url = "github:esp0xdeadbeef/network-renderer-wireguard/6b583f554598d7d1567fc7776e13184eccb51ea2";
      inputs.nixpkgs.follows = "nixpkgs-legacy-prod";
      inputs.network-control-plane-model.follows = "network-control-plane-model-legacy-prod";
      inputs.network-realization-model.follows = "network-realization-model-legacy-prod";
    };

    network-renderer-containerlab-linux-backend = {
      url = "github:esp0xdeadbeef/network-renderer-containerlab-linux-backend";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.network-realization-model.follows = "network-realization-model";
      # NO OVERRIDES FOR INPUTS THE DEPENDENCY DOES NOT HAVE.
      #
      # This entry also carried
      #
      #   inputs.network-compiler.follows = "network-compiler";
      #   inputs.network-forwarding-model.follows = "network-forwarding-model";
      #
      # but `network-renderer-containerlab-linux-backend`'s flake declares only nixpkgs,
      # network-control-plane-model, network-labs and network-realization-model. Nix warns
      # for every one of them on every evaluation:
      #
      #   warning: input 'network-renderer-containerlab-linux-backend' has an override for a
      #   non-existent input 'network-compiler'
      #
      # and an override that cannot apply cannot change a derivation -- so they were dead
      # weight that made every consumer's output noisy. What a dependency's inputs FOLLOW is
      # the consumer's decision; what inputs it HAS is its own, and this file may not invent
      # them.
      inputs.network-control-plane-model.follows = "network-control-plane-model";
      inputs.network-labs.follows = "network-labs";
    };

    llm-agents = {
      url = "github:numtide/llm-agents.nix";
    };

    cheat-sheets = {
      url = "github:esp0xdeadbeef/cheat.sheets";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    lanzaboote = {
      url = "github:nix-community/lanzaboote";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    luz-nvim = {
      url = "github:miniluz/luz-nvim";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Home manager
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # sops:
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Network/infrastructure diagrams, via profiles.nixos.topology.
    #
    # nix-topology is a NixOS *module*, not a CLI: it has no runnable app and
    # no standalone command, so the only entrypoint is a build output of a
    # configuration that imports it --
    #   nix build .#nixosConfigurations.<host>.config.topology.output
    # Rendered by the evaluating machine (graphviz/elk), so it works for the
    # aarch64 hosts from an x86_64 workstation without an aarch64 builder.
    #
    # Only the hosts importing profiles.nixos.topology depend on this input;
    # nothing else in the fleet evaluates it.
    nix-topology = {
      url = "github:oddlama/nix-topology";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # hardware:
    # Upstream nixos-hardware, UNPINNED on purpose: flake.lock is the pin, so
    # `nix flake update nixos-hardware` moves every host at once and nothing in
    # this repo hardcodes a fork rev for hardware nobody forked.
    #
    # Two inputs below carry fork-only content and are pinned by rev; they are
    # used ONLY by the hosts that need them (see each comment).
    nixos-hardware.url = "github:NixOS/nixos-hardware";

    # Fork carrying the Banana Pi BPI-R4 Pro support (bananapi/bpi-r4-pro),
    # which upstream does not have yet (upstream bananapi/ has bpi-sm10 only).
    #
    # Used ONLY by s-nodus and s-nodus-nixos-hardware.  Everything else -- the
    # laptops and the Dell servers -- uses the upstream `nixos-hardware` above,
    # so board-specific work never lands on them.
    #
    # The pin is a SQUASHED single commit (`bananapi/bpi-r4-pro: init`) on the
    # `bananapi-bpi-r4-pro-upstream` branch, which is the head of upstream PR
    # https://github.com/NixOS/nixos-hardware/pull/2124 and is based on
    # upstream master, so the module content is identical to the 37-commit
    # `bananapi-bpi-r4-pro-efi` development branch it was collapsed from --
    # just with the debugging history (`fix(...)` rounds and three `BLOCKED`
    # commits recording dead ends) not shipped.  The reasoning those commits
    # carried lives in the module's own comments instead.
    #
    # The board builds its own boot chain (BL2 + FIP carrying BL31 and U-Boot
    # with CONFIG_EFI_LOADER) and boots an ESP through systemd-boot, instead of
    # the signed vendor OpenWrt firmware and its raw FIT.
    nixos-hardware-bpi-r4-pro = {
      url = "github:esp0xdeadbeef/nixos-hardware/c3cb4486289d9071b0d76fe717b2a6c9feb40552";
      # Share the fleet's nixpkgs rather than pulling the fork's own pin into
      # the module system as a second nixpkgs.
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Same fork, but on the `x13s-pr1751-sync` branch: upstream PR #1751's x13s
    # rework (`hardware.lenovo.x13s.*` options, feature-keyed kernel patch
    # series under `lenovo/thinkpad/x13s/patches/<feature>/<kernel-baseline>/`)
    # plus our fork-only Bluetooth MAC race fix. Used ONLY by l-portal-unstable,
    # so the pinned `nixos-hardware` input above stays the rollback target for
    # every deployed host.
    #
    # The branch is a fast-forward of the PR head (commit `9685e109`, PR
    # updated 2026-12-04) with two fork-only commits on top, neither of which
    # is in the PR (the PR head still carries the older btmon-ring-buffer
    # wait):
    #
    #   1. `fix(thinkpad/x13s): wait for a mgmt index before setting the
    #      Bluetooth MAC` -- poll `btmgmt info` for a management index with a
    #      bounded deadline instead of waiting for a btmon log string, and make
    #      the address set idempotent.
    #   2. `fix(thinkpad/x13s): make the Bluetooth serdev rebind opt-in` -- the
    #      rebind moved behind `hardware.lenovo.x13s.bluetoothMACRebind`,
    #      default OFF, because on 6.18.x writing `unbind` to
    #      `/sys/bus/serial/drivers/hci_uart_qca` oopses in `qca_close` ->
    #      `debugfs_remove` (preempt_count 1), killing the unit with SIGSEGV and
    #      leaving the controller unbound for the rest of the boot. Without the
    #      option the unit fails fast with a clear message instead.
    #
    # These are the reason this input is a fork rather than
    # `github:BrainWart/nixos-hardware/x13s-updates` directly. When they land
    # upstream, drop this input and follow the PR head.
    #
    # The branch carries no bananapi content: it is cut from the PR head, not
    # from the pre-EFI fork lineage. The BPI-R4 Pro module is the separate
    # `nixos-hardware-bpi-r4-pro` input above.
    #
    # The PR is still open upstream; when it merges, drop this input and point
    # `nixos-hardware` at the upstream rev instead.
    nixos-hardware-x13s = {
      url = "github:esp0xdeadbeef/nixos-hardware/3508fcd6107ccd48ac66fc5caa808bba1fea10bb";
      # Follow the fleet's nixpkgs instead of the fork's own pin. The x13s
      # module only contributes board support; pulling a second nixpkgs into the
      # module system makes `nix.registry.nixpkgs` ambiguous.
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    impermanence = {
      url = "github:nix-community/impermanence";
      # inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # To get spotify / widevine working on a x13s laptop:
    nixos-aarch64-widevine = {
      url = "github:epetousis/nixos-aarch64-widevine";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # integrated:
    # nix run github:Mic92/nixos-shell -- --flake .#vm
    #
    # nixos-shell 2.3.0 (upstream 59c2a95) replaced 9p with virtiofs and sets
    # `virtualisation.sharedDirectories.{writable,cache}`, which only exist on
    # nixpkgs 26.11+. The 26.05 option of the same name is the older 9p shape
    # (source/target/securityModel), so only this module evaluates here.
    #
    # The 2.2.0 (9p) input is deliberately gone: 2.2.0 defines
    # `boot.initrd.systemd.enable` (nixos-shell-config.nix), which 26.11
    # removed, so importing it into any guest of this flake is a hard
    # evaluation error. Every guest builds from the flake's 26.11 `nixpkgs`.
    # Guests on an older tree again would need it reintroduced deliberately.
    # library/10-vms/nixos-shell-vm/1-helpers/nixos-shell-select.nix is the one
    # place that module is chosen.
    nixos-shell-virtiofs.url = "github:Mic92/nixos-shell/2.3.0";

    nixos-shell-vm-manager = {
      url = "github:esp0xdeadbeef/nixos-shell-vm-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-winddk = {
      url = "github:esp0xdeadbeef/nixos-winddk";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    pin-refresh-source = {
      url = "github:esp0xdeadbeef/nixos";
      flake = false;
    };

    # Vendor firmware for the BPI-R4 Pro 4E (MT7988A): the signed BL2 + ARM-TF
    # FIP blobs the MT7988 BootROM/BL2 need to boot at all.  They cannot be
    # built from source.  Sliced from the vendor OpenWrt SD image by
    # nixos/server/s-nodus/firmware.nix, which pins them by content hash.
    #
    # The image is large (~268 MiB) and is not redistributable, so it is NOT
    # an input here: point the flash script at a local copy (see
    # nixos/server/s-nodus/README.md).  The resulting blobs (~8 MiB) are small
    # and pinned by hash in firmware.nix.

  };

  outputs =
    { self
    , nixpkgs
    , home-manager
    , ...
    }@inputs:
    let
      lib = nixpkgs.lib;
      inherit (self) outputs;

      systems = [
        "aarch64-linux"
        "i686-linux"
        "x86_64-linux"
        "aarch64-darwin"
      ];

      forAllSystems = lib.genAttrs systems;

      root = ./.;

      repoLib = import ./library/imports.nix { inherit lib; };
      relativeRepo = import ./library/relative-repo.nix { inherit lib root; };

      profiles = import ./profiles;

      # Host architecture.
      #
      # Most hosts are x86_64, so a host only states a system when that would be
      # wrong (the X13s is Qualcomm ARM64; the cobalt router VMs run under KVM on
      # an aarch64 board). The declaration lives next to the host in
      # `<host>/system.nix`, so flake.nix does not accumulate host names:
      #
      #   <host>/system.nix   { system = "aarch64-linux"; }
      #
      # Optional; the default is x86_64-linux.
      hostSystemFor =
        path:
        let
          f = root + "/${path}/system.nix";
        in
        if builtins.pathExists f then (import f).system or "x86_64-linux" else "x86_64-linux";

      # A host may also state which nixpkgs tree it is built from:
      #
      #   <host>/nixpkgs.nix   { nixpkgs = "nixpkgs-unstable"; }
      #
      # Optional; the default is the flake's `nixpkgs` input. Only hosts that
      # deliberately run a *different* tree need one -- today that is
      # l-portal-unstable alone. Hosts on the default release need no file: a
      # per-host `nixpkgs.nix` restating what `inputs.nixpkgs` already is only
      # creates a second place to keep in sync.
      hostDecl =
        file:
        path:
        let
          f = root + "/${path}/${file}";
        in
        if builtins.pathExists f then import f else { };

      # Every nixpkgs tree this flake carries, discovered rather than listed: a
      # nixpkgs input exposes both `lib` and `legacyPackages`. Adding a pin to
      # `inputs` makes it selectable with no edit here.
      #
      # `home-manager` matches that shape too but is a downstream *consumer* of
      # nixpkgs, not a tree to build a host from, so it is excluded by name.
      nixpkgsInputs = lib.filterAttrs
        (
          inputName: input:
            inputName != "home-manager" && lib.isAttrs input && input ? lib && input ? legacyPackages
        )
        inputs;

      # A host's tree must also provide its *module system*: NixOS evaluates its
      # options with `lib` from the tree that supplies `nixosSystem`, while
      # `pkgs` comes from `nixpkgs.pkgs`. Mixing the two -- unstable packages
      # under the 26.05 module system -- fails deep inside NixOS (e.g.
      # `lib.services.configure` receiving `lib` from one nixpkgs and `pkgs`
      # from another, where `importService` does not exist). The selection
      # therefore happens here, before instantiation.
      #
      # The host still decides; this only reads the decision.
      # The nixpkgs input a host selects, defaulting to the primary tree.
      hostNixpkgsInput = path: (hostDecl "nixpkgs.nix" path).nixpkgs or "stable";

      nixpkgsFor =
        path:
        let
          selected = hostNixpkgsInput path;
        in
        if selected == "stable" then
          nixpkgs
        else if nixpkgsInputs ? ${selected} then
          nixpkgsInputs.${selected}
        else
          throw "unknown nixpkgs input '${selected}' (known: stable, ${lib.concatStringsSep ", " (builtins.attrNames nixpkgsInputs)})";

      # ------------------------------------------------------------
      # STRUCTURAL HOST ROOTS (semantic, stable)
      # ------------------------------------------------------------
      hostRoots = [
        "nixos/laptop"
        "nixos/server"
        "nixos/virtual-machine/nixos-shell-vm"
        "nixos/virtual-machine/dedicated-vm"
        "nixos/virtual-machine/nixos-anywhere"
      ];

      # List direct subdirectories
      listDirs =
        path:
        let
          abs = root + "/${path}";
        in
        if builtins.pathExists abs then
          lib.filterAttrs (_: v: v == "directory") (builtins.readDir abs)
        else
          { };

      # Discover all hosts automatically
      hosts = lib.foldl'
        (
          acc: base: acc // lib.mapAttrs (name: _: "${base}/${name}") (listDirs base)
        )
        { }
        hostRoots;

      repoOverlays =
        if builtins.pathExists ./overlays then
          import ./overlays
            {
              inherit inputs relativeRepo;
            }
        else
          { };

      overlaysList = builtins.attrValues repoOverlays;

    in
    {
      lib = repoLib // {
        inherit hosts;
      };

      packages =
        if builtins.pathExists ./pkgs then
          forAllSystems
            (
              system:
              let
                pkgs = import nixpkgs {
                  inherit system;
                  config = {
                    allowUnfree = true;
                    android_sdk.accept_license = true;
                  };
                  overlays = overlaysList;
                };
              in
              import ./pkgs {
                inherit pkgs system;
                inherit (pkgs) lib;
              }
            )
        else
          { };

      formatter = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        pkgs.writeShellApplication {
          name = "fmt-nix-only";
          runtimeInputs = [ pkgs.nixpkgs-fmt ];
          text = ''
            if [ "$#" -eq 0 ]; then
              exec nixpkgs-fmt .
            fi

            nix_files=()
            for path in "$@"; do
              case "$path" in
                *.nix) nix_files+=("$path") ;;
              esac
            done

            if [ "''${#nix_files[@]}" -eq 0 ]; then
              echo "No .nix files supplied; skipping formatter." >&2
              exit 0
            fi

            exec nixpkgs-fmt "''${nix_files[@]}"
          '';
        }
      );

      overlays = repoOverlays;

      nixosModules = if builtins.pathExists ./modules/nixos then import ./modules/nixos else { };
      homeManagerModules =
        if builtins.pathExists ./modules/home-manager then
          import ./modules/home-manager { inherit relativeRepo; }
        else
          { };

      inherit profiles;

      # ------------------------------------------------------------
      # GENERATED NIXOS CONFIGURATIONS
      # ------------------------------------------------------------
      # One configuration per discovered host directory, host-agnostic.
      #
      # The *whole* `nixosSystem` comes from the tree the host selects, not just
      # its package set: NixOS evaluates its options with `lib` from the tree
      # that supplied `nixosSystem`, so pointing only `nixpkgs.pkgs` at another
      # nixpkgs mixes two module systems and fails deep inside NixOS (a service
      # defined by one nixpkgs being built with the other's `lib.services`).
      # Taking `lib` and `pkgs` from the same tree is the only consistent
      # arrangement; see `nixpkgsFor` above.
      nixosConfigurations =
        let
          # `name` is the registry name and is passed to modules unchanged: it
          # is what `networking.hostName`, the SOPS host globs, the nebula
          # identity and the VM inventory key off, so a build variant below
          # must not be able to rename a machine by existing.
          mkHost =
            name: path: extraModules:
            (nixpkgsFor path).lib.nixosSystem {
              system = hostSystemFor path;

              specialArgs = {
                inherit
                  inputs
                  outputs
                  profiles
                  relativeRepo
                  self
                  name
                  ;

                # Whether this host is built from something other than the
                # flake's primary nixpkgs. Modules need to know: a host on an
                # alternate tree must not also act as that tree's registry
                # source (see profiles/nixos/nixpkgs/alternate-tree.nix).
                usesAlternateNixpkgs = hostNixpkgsInput path != "stable";

                # Guest architecture for this configuration.  Defaults to
                # x86_64-linux and is overridden per host/VM through
                # `<host>/system.nix`, so VM modules never hardcode it.
                vmSystem = hostSystemFor path;

                # Every nixos-shell VM image this flake defines, keyed by VM
                # name, computed HERE rather than via
                # `self.nixosConfigurations.<vm>` from inside a hypervisor's own
                # module tree. `specialArgs` is resolved before module
                # evaluation, so a hypervisor module reaching into that attrset
                # would re-enter it and fail with `attribute '<vm>' missing`
                # while building its rootfsImage. Building the mapping from the
                # complete attrset cannot cycle.
                #
                # This is generic and names no host: which VMs a hypervisor
                # actually runs, and on which bridge, is declared by that host
                # (s-nodus: ./vm-host.nix and ./vm-images.nix, the latter also
                # carrying the content-pinned production image).
                #
                # Restricted to registry hosts (`hosts`): the -cross-<arch>
                # build variants below are alternative evaluations of the SAME
                # machine, not additional VMs, and must never appear in a
                # hypervisor's instance list.
                derivedVmImages = lib.mapAttrs
                  (_vm: cfg: cfg.config.system.build.nixos-shell)
                  (
                    lib.filterAttrs
                      (vm: cfg: lib.hasAttr vm hosts && cfg.config.system.build ? nixos-shell)
                      self.nixosConfigurations
                  );
              };

              modules = [
                # Applies to every host, and is inert unless the host is built
                # from a non-primary nixpkgs tree (see the module's comment).
                profiles.nixos.nixpkgs.alternate-tree

                (./. + "/${path}")
              ] ++ extraModules;
            };

          # Build-platform variants of the aarch64 hosts.
          #
          # `nixpkgs.buildPlatform` is the only way to say "compile this aarch64
          # system with an x86_64 toolchain": nixpkgs then selects the cross
          # stdenv (`localSystem = buildPlatform`, `crossSystem = hostPlatform`)
          # and every derivation in the graph carries
          # `system = buildPlatform.system`, i.e. x86_64-linux. Such a graph is
          # schedulable on any x86_64 builder with no aarch64 CPU, no emulation
          # and no VM in the loop.
          #
          # It cannot be selected at build time by the builder: a derivation's
          # `system` is fixed when the graph is instantiated, so "if the builder
          # is X, compile cross" is not expressible -- hence an explicit flake
          # output instead of a flag. The interfaces are
          # `nix build .#nixosConfigurations.<host>-cross-<arch>...` and
          # `nixos-rebuild --flake .#<host>-cross-<arch>`.
          #
          # `lib.hosts` deliberately does NOT contain the variant name: only the
          # flake attribute carries the suffix, and enumerations that mean "the
          # fleet" (the CI host matrix, the prebuild authority, the topology
          # graph, the VM inventory) must read `lib.hosts`, not this attrset.
          #
          # A cross-built system has different store paths from the native one,
          # so it cannot substitute from cache.nixos.org and must not replace
          # the host's own configuration: it is a build target for media
          # (mk-sd-image.sh, nixos-rebuild --target-host), not a new source of
          # truth.
          crossBuildPlatform = "x86_64-linux";

          # `-cross-x86_64`, not `-cross64`: the suffix names the build platform
          # (spelled like `nixpkgs.buildPlatform.system`), so an attribute that
          # looks like a machine model cannot be mistaken for one in a deploy
          # loop.
          crossSuffix = "-cross-${lib.head (lib.splitString "-" crossBuildPlatform)}";

          cross = { nixpkgs.buildPlatform = lib.mkForce crossBuildPlatform; };

          configurationsFor =
            name: path:
            { ${name} = mkHost name path [ ]; }
            // lib.optionalAttrs (lib.hasPrefix "aarch64-" (hostSystemFor path)) {
              "${name}${crossSuffix}" = mkHost name path [ cross ];
            };
        in
        lib.concatMapAttrs configurationsFor hosts;

    };
}
