{
  description = "A Nix flake module I use to configure my editor for my projects.";

  inputs = {
    flake-parts.url = "github:hercules-ci/flake-parts";
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    tikal-prelude = {
      url = "github:netogallo/tikal-prelude";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    ferngeist-acp-gateway = {
      # The ferngeist-acp-gateway repository is a plain Go project
      # without a flake.nix, so it is fetched as a non-flake input:
      # 'inputs.ferngeist-acp-gateway' is the store path of the
      # source tree, pinned here by rev and narHash. It is built
      # from source with 'buildGoModule' in
      # ferngeist-acp-gateway/config.nix.
      url = "github:arafatamim/ferngeist-acp-gateway";
      flake = false;
    };
  };

  outputs = inputs@{ self, flake-parts, nixpkgs, tikal-prelude, ferngeist-acp-gateway, ... }:
  flake-parts.lib.mkFlake { inherit inputs; } ({ flake-parts-lib, ... }:
    let
      inherit (flake-parts-lib) importApply;
      flakeModule = importApply ./flakeModule.nix { devtools-flake = self; };
    in
    {
      imports = [
        #./flakeModule.nix
        # To import an internal flake module: ./other.nix
        # To import an external flake module:
        #   1. Add foo to inputs
        #   2. Add foo as a parameter to the outputs function
        #   3. Add here: foo.flakeModule
      ];
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" "x86_64-darwin" ];
      perSystem = { config, self', inputs', pkgs, system, ... }: {
        # Per-system attributes can be defined here. The self' and inputs'
        # module parameters provide easy access to attributes of the same
        # system.
      };
      flake = flake-parts.lib.mkFlake { inherit inputs; } {
        imports = [
          flakeModule
          ./examples/flakeModule.nix
        ];
        systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" "x86_64-darwin" ];
        # The usual flake attributes can be defined here, including system-
        # agnostic ones like nixosModule and system-enumerating ones, although
        # those are more easily expressed in perSystem.
        flake = {
          flakeModules.default = flakeModule;
        };
      };
    });
}
