{ devtools-flake, ... }: { self, inputs, lib, flake-parts-lib, ... }:
let
  imports = [
    ./presets/flakeModule.nix
    ./neovim/default.nix
    ./llm-netogallo/config.nix
    ./opencode/config.nix
    ./python/config.nix
    ./lite-llm/config.nix
    ./prelude/config.nix
    ./llm-providers/config.nix
    ./llm-providers/prelude.nix
    ./llm-agent/config.nix
    ./sandbox/config.nix
    ./ferngeist-acp-gateway/config.nix
  ];
  inherit (flake-parts-lib) mkPerSystemOption;
  perSystem = { system, ... }:
  let
    inherit (devtools-flake.inputs) nixpkgs tikal-prelude;
  in
    {
      config._module.args = {
        inherit (inputs) nixpkgs;
        # The tikal-prelude overlay is applied to the host's package set
        # below; it is also exposed as a module argument so that the
        # sandbox setup modules (sandbox/setup-nspawn.nix and
        # sandbox/setup-qemu.nix) can apply it to the sandbox's own
        # nixpkgs instance. This makes 'pkgs.tikal' available to every
        # NixOS module imported into a sandbox (e.g. the python
        # 'nixos-module'), not just to the flake-level evaluation.
        tikal-overlay = tikal-prelude.overlays.tikal-prelude;
        pkgs = import nixpkgs {
          inherit system;
          overlays = [ tikal-prelude.overlays.tikal-prelude ];
        };
      };
    }
  ;
in
{
  inherit imports;
  options.perSystem = mkPerSystemOption perSystem;
  config._module.args = { inherit devtools-flake; };
}
