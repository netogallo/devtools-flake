/**
This module is responsible for generating the flake attributes that
result from a ferngeist-acp-gateway configuration: a
'devtools/<name>' application that runs the ferngeist gateway
directly on the host (no container).

The container wrapping itself is owned by 'sandbox' (see
sandbox/config.nix and sandbox/setup-nspawn.nix): a sandbox imports
the ferngeist 'nixos-module' (computed in
ferngeist-acp-gateway/config.nix) through its 'nixos-modules' option
to run the gateway inside a sandbox (currently a systemd-nspawn
container; a QEMU virtual machine mode is also available through
'virtualisation-mode'), following the same pattern used by
'opencode' to be consumed by 'sandbox' and by 'llm-agent' to consume
'llm-providers' in 'examples/flakeModule.nix'.

The application runs the 'ferngeist-gateway' binary (built from
'cmd/ferngeist', see ferngeist-acp-gateway/config.nix) with the
configured additional 'packages' available in PATH.
*/
{
  ferngeist-name,
  ferngeist-config
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib) mkIf;

  # The ferngeist gateway built from source, built against the
  # host's package set.
  ferngeist-pkg = ferngeist-config.ferngeist-package pkgs;

  # The additional packages configured alongside the gateway, built
  # against the host's package set.
  packages = ferngeist-config.packages pkgs;

  # A derivation exposing the configured additional packages through
  # a single 'bin' directory, used to populate PATH of the wrapper.
  packages-env = pkgs.buildEnv {
    name = "ferngeist-${ferngeist-name}-env";
    paths = packages;
    pathsToLink = [ "/bin" ];
  };

  # The ferngeist-gateway binary ('meta.mainProgram' of the built
  # package, set in ferngeist-acp-gateway/config.nix).
  ferngeist-bin = lib.getExe ferngeist-pkg;

  # The launcher is a 'writeScript' (its store path is the executable
  # itself) so that 'app.program = "${launch-ferngeist}"' is a valid
  # single-path placeholder, matching the pattern used by the
  # 'opencode' and 'lite-llm' apps. The configured additional packages
  # are made available through PATH.
  launch-ferngeist = pkgs.writeScript "launch-${ferngeist-name}" ''
    #!${pkgs.bash}/bin/bash
    set -e
    export PATH=${packages-env}/bin:$PATH
    exec ${ferngeist-bin} "$@"
  '';
in
{
  config.apps."devtools/${ferngeist-name}" = mkIf ferngeist-config.enable {
    type = "app";
    program = "${launch-ferngeist}";
    meta.description = "Run the '${ferngeist-name}' ferngeist-acp-gateway configuration.";
  };
}