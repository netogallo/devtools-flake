/** This file holds the flake configuration spec for the
*   'ferngeist-acp-gateway' development tool
*   (https://github.com/arafatamim/ferngeist-acp-gateway). A
*   ferngeist-acp-gateway configuration defines how the ferngeist
*   gateway is built from source and exposes:
*   - A runnable flake app ('devtools/<name>') that runs the
*     ferngeist gateway directly on the host (no container).
*   - A NixOS module ('nixos-module') that installs the same
*     package inside a sandbox container (see
*     'development-tools.sandbox').
*
*   Multiple named ferngeist configurations can coexist in the same
*   flake; each is exposed as its own app and its own NixOS module,
*   following the same style used by 'opencode' (see
*   opencode/config.nix) and 'sandbox' (see sandbox/config.nix).
*/
top@{ self, inputs, lib, config, flake-parts-lib, ... }:
let
  inherit (lib) types mkOption literalExpression;
  inherit (flake-parts-lib) mkPerSystemOption;
  flake-config = config;

  # The ferngeist source, fetched as a flake input (see flake.nix).
  # It is a Go module (see go.mod); 'buildGoModule' is used to build
  # it, so the source is consumed verbatim and the vendored Go
  # modules are fetched by the nix tooling.
  ferngeist-src = inputs.ferngeist-acp-gateway;

  # A short version string derived from the pinned source rev, used
  # to satisfy the '-X main.buildVersion' ldflag that the ferngeist
  # CLI requires to start (see the project's README: "The
  # buildVersion ldflag is required; the CLI refuses to start
  # without it").
  ferngeist-version = ferngeist-src.shortRev or "dev";
  ferngeist-commit = ferngeist-src.shortRev or "none";

  ferngeist-spec = types.submodule ({ config, name, ... }:
  let
    # The NixOS module contributed by this ferngeist instance. It
    # installs the ferngeist gateway (built from the pinned source)
    # plus any additional 'packages' configured by the user; the
    # container host setup (networking, user, bind mounts, ...) is
    # owned by 'sandbox'. The module is pkgs-independent (it receives
    # the container's package set through its own arguments) and is
    # derived solely from the readonly options below, so it does not
    # introduce a self-reference cycle.
    nixos-module = { pkgs, ... }: {
      environment.systemPackages =
        [ (config.ferngeist-package pkgs) ] ++ config.packages pkgs;

      # Todo: this module should include an option to configure
      # the ferngeist gateway service. The service is spawned
      # by running 'ferngeist-gateway daemon run --lan" from
      # the generated ferngeist-package. This should be hoisted
      # as a systemd service named '<name>-ferngeist-gateway'.
      # If this service is enabled, also open the firewall
      # port 5788
      # See 'examples/flakeModule.nix' for reference on how this
      # option is to be used.
    };
  in
  {
    options = {
      enable = mkOption {
        type = types.bool;
        description = ''
          Enable this ferngeist-acp-gateway configuration. This
          triggers the creation of the application used to run the
          ferngeist gateway on the host. The 'nixos-module' is always
          available, regardless of this flag, so that a sandbox can
          import it even when the host-side app is not built.
        '';
        default = false;
      };

      packages = mkOption {
        type = types.functionTo (types.listOf types.package);
        description = ''
          Additional packages to make available alongside the
          ferngeist gateway, both on the host (through the
          'devtools/<name>' app) and inside a sandbox container
          (through the 'nixos-module'). The option takes a function
          which receives the package set used to build the app (or
          the container, when imported as a NixOS module) and returns
          the list of packages to install. The ferngeist gateway
          itself is always installed and does not need to be listed
          here.
        '';
        default = ps: [ ];
        defaultText = literalExpression "ps: [ ]";
        example = literalExpression ''
          ps: [ ps.git ps.ripgrep ]
        '';
      };

      ferngeist-package = mkOption {
        type = types.functionTo types.package;
        readOnly = true;
        description = ''
          The ferngeist gateway built from source, as a function from
          the package set to the resulting derivation. The package is
          built with 'buildGoModule' against the ferngeist source
          pinned by the 'ferngeist-acp-gateway' flake input, with the
          '-X main.buildVersion' ldflag the CLI requires set from the
          pinned rev. The main binary is 'ferngeist-gateway' (built
          from 'cmd/ferngeist').
        '';
      };

      nixos-module = mkOption {
        type = types.deferredModule;
        readOnly = true;
        description = ''
          A NixOS module that installs this ferngeist configuration
          inside a sandbox container. The module is computed from
          'ferngeist-package' and 'packages' and is read-only; pass
          it to a sandbox's 'nixos-modules' to run the ferngeist
          gateway inside the container, e.g.

            development-tools.ferngeist-acp-gateway.<name>.nixos-module

            development-tools.sandbox.<sandbox>.nixos-modules = [
              development-tools.ferngeist-acp-gateway.<name>.nixos-module
            ];
        '';
      };
    };

    config = {
      # Build the ferngeist gateway from source with the nix Go
      # tooling ('buildGoModule'). The source comes from the
      # 'ferngeist-acp-gateway' flake input; the Go modules are
      # vendored by nix through 'vendorHash'. The main package is
      # 'cmd/ferngeist' (see the project's build instructions), which
      # produces the 'ferngeist-gateway' binary. The
      # '-X main.buildVersion' ldflag is required for the CLI to
      # start, so it is always set from the pinned source rev.
      ferngeist-package = pkgs:
        pkgs.buildGoModule {
          pname = "ferngeist-gateway";
          version = ferngeist-version;
          src = ferngeist-src;
          # The main package is 'cmd/ferngeist' (see the project's
          # build instructions:
          #   go build ... -o ferngeist-gateway ./cmd/ferngeist
          # 'go install ./cmd/ferngeist' produces a binary named
          # 'ferngeist' (the last path component); rename it to the
          # project's canonical 'ferngeist-gateway' so the published
          # command name is available on the host and inside a
          # sandbox.
          subPackages = [ "cmd/ferngeist" ];
          postInstall = ''
            if [ -e "$out/bin/ferngeist" ] && [ ! -e "$out/bin/ferngeist-gateway" ]; then
              mv "$out/bin/ferngeist" "$out/bin/ferngeist-gateway"
            fi
          '';

          # The 'buildVersion' ldflag is required; the CLI refuses
          # to start without it (see the project's README). 'main'
          # also reads 'buildCommit', so set both from the pinned
          # rev to keep the build self-contained and reproducible.
          ldflags = [
            "-X main.buildVersion=${ferngeist-version}"
            "-X main.buildCommit=${ferngeist-commit}"
          ];

          meta.mainProgram = "ferngeist-gateway";

          # The Go module checksum of the vendored dependencies,
          # computed by replicating 'buildGoModule's 'go-modules'
          # fixed-output derivation: 'go mod vendor' (with the same
          # Go toolchain, 'pkgs.go') followed by the recursive sha256
          # NAR hash of the resulting 'vendor' directory. As the
          # ferngeist source is pinned by the flake input, this is a
          # fixed value per pinned rev; update it together with the
          # input when bumping the rev.
          vendorHash = "sha256-P7gME+EC+AIZju0IC8qFzjq5HuAyQ1TNqQuGb4AVGwY=";
        };

      nixos-module = nixos-module;
    };
  });

  perSystem = { pkgs, ... }:
  let
    # One module per configured ferngeist instance.
    to-ferngeist = name: ferngeist:
      {
        imports = [
          (import ./setup.nix { ferngeist-name = name; ferngeist-config = ferngeist; })
        ];
      }
    ;
    imports = lib.attrValues (
      lib.mapAttrs to-ferngeist flake-config.development-tools.ferngeist-acp-gateway
    );
  in
  {
    inherit imports;
  };
in
{
  options = {
    development-tools.ferngeist-acp-gateway = mkOption {
      type = types.attrsOf ferngeist-spec;
      description = ''
        The 'ferngeist-acp-gateway' development tool builds the
        ferngeist gateway
        (https://github.com/arafatamim/ferngeist-acp-gateway) from
        source. Each attribute becomes an individual configuration
        exposed as its own app ('devtools/<name>') that runs the
        ferngeist gateway directly on the host, and contributes a
        NixOS module ('nixos-module') that can be imported by a
        'sandbox' container to run the gateway inside it.
      '';
      default = { };
    };
    perSystem = mkPerSystemOption perSystem;
  };
}
