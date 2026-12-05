/**
A NixOS module that builds a systemd-nspawn container from a NixOS
configuration, replacing the upstream 'nspawn-container' module from
nixpkgs ('nixos/modules/virtualisation/nspawn-container/default.nix').

This is derived from the upstream module but differs in two ways that
matter for the sandbox launcher:

  1. It does not add '--private-users=no', '--private-network' or the
     build-sandbox specific '/proc' and '/sys' host binds to the
     default nspawn options, so the configuration can set its own
     '--private-users' mapping (and networking setup) through
     'virtualisation.systemd-nspawn.options'. The upstream module
     hardcodes '--private-users=no' without a way to remove it, which
     prevented the sandbox from running inside its own user namespace
     and forced the launcher to strip the option (and the
     '/proc', '/sys' and '--private-network' defaults) out of the
     generated script with 'replaceStrings'.

  2. It exposes 'virtualisation.systemd-nspawn.bind-mounts', a list of
     '--bind=...' strings emitted unescaped into the launcher script
     so that shell expansions and environment variables (for example
     '$HOME') are expanded by the shell at runtime rather than at Nix
     evaluation time. This lets the launcher bind mount directories
     whose host path is only known when the launcher runs.

The 'run-nspawn' helper is reused verbatim from the upstream module:
only the NixOS option surface above it is replaced.
*/
{ nixpkgs }:
{ config, pkgs, lib, ... }:
let
  inherit (lib) types;
  cfg = config.virtualisation;
in
{
  options = {

    virtualisation.cmdline = lib.mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "systemd.unit=rescue.target"
        "systemd.log_level=debug"
        "systemd.log_target=console"
      ];
      description = ''
        Command line arguments to pass to the init process (likely systemd).
        Useful for debugging.
      '';
    };

    virtualisation.rootDir = lib.mkOption {
      type = types.str;
      default = "./${config.system.name}-root";
      defaultText = lib.literalExpression ''"./''${config.system.name}-root"'';
      description = ''
        Path to a directory for the root filesystem for the container.
        The directory will be created on startup if it does not
        exist.
      '';
    };

    virtualisation.systemd-nspawn = {

      package = lib.mkPackageOption pkgs "systemd" { };

      options = lib.mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "--bind=/home:/home" ];
        description = ''
          Options passed to systemd-nspawn, escaped as literal shell
          arguments. See
          [systemd-nspawn docs](https://www.freedesktop.org/software/systemd/man/latest/systemd-nspawn.html)
          for a complete list.

          Note that, unlike the upstream 'nspawn-container' module,
          this does not add '--private-users=no', '--private-network'
          or any '/proc'/'/sys' host binds by default; set them here
          when needed (for example '--private-users=<base>:65536' to
          run the container inside its own user namespace).
        '';
      };

      bind-mounts = lib.mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "--bind=$HOME/container/home:/home/nixos" ];
        description = ''
          Bind mount specifications ('--bind=...' style options) to
          pass to systemd-nspawn. Unlike
          'virtualisation.systemd-nspawn.options', these strings are
          emitted unescaped into the launcher script, so shell
          expansions and environment variables (for example
          '$HOME') are expanded by the shell at runtime rather than
          at Nix evaluation time. Use this for bind mounts whose host
          path is only known when the launcher runs.
        '';
      };

    };
  };

  config = {
    boot.isNspawnContainer = true;

    assertions = [
      {
        assertion = config.specialisation == { };
        message = ''
          Setting 'specialisation' is disallowed for systemd-nspawn container configurations.
          Activating a specialisation requires creating SUID wrappers (e.g., for 'sudo'),
          which is prohibited within the Nix build sandbox where the test is run.
        '';
      }
    ];

    # TODO(arianvp): Remove after https://github.com/NixOS/nixpkgs/pull/480686 is merged
    console.enable = true;

    # Default nspawn options. Unlike the upstream 'nspawn-container'
    # module, '--private-users=no', '--private-network' and the
    # '/proc'/'/sys' host binds are intentionally NOT added here:
    #
    #   * '--private-users=no' would prevent the configuration from
    #     running the container inside its own user namespace; the
    #     caller sets '--private-users=<base>:65536' through
    #     'virtualisation.systemd-nspawn.options' when that is desired.
    #
    #   * '--private-network' would conflict with the network namespace
    #     created and passed by 'run-nspawn' through
    #     '--network-namespace-path'.
    #
    #   * the '/proc' and '/sys' host binds are only needed when the
    #     container is built inside the Nix build sandbox (which cannot
    #     mount 'procfs'/'sysfs'); the real launch path runs under
    #     real root where systemd-nspawn mounts them itself.
    #
    # '--keep-unit' and '--register=no' are also NOT added here, even
    # though the upstream module includes them: they are build-sandbox
    # specific (they disable unit allocation / registration with
    # systemd-machined, which is not available in the Nix build
    # sandbox). On a real host, systemd-machined IS available, and
    # nspawn needs to register a new scope with it so that the host
    # delegates a cgroup subtree to the container. Without that
    # delegation, systemd inside the container (running in a user
    # namespace via '--private-users') cannot create its
    # '/init.scope' cgroup and fails to allocate the manager object.
    # The test path uses the upstream module (via the NixOS test
    # framework's 'containers.<name>' machinery), so these
    # build-sandbox options do not belong in this module.
    #
    # '--capability=CAP_SETFCAP' is added so that the container's
    # root (uid 0 in the user namespace) can set file capabilities
    # (via 'setcap') on security wrapper binaries during activation.
    # NixOS's 'security.wrappers' system (enabled by default) uses
    # 'setcap' to grant capabilities like 'cap_net_raw+ep' to wrapper
    # programs so that non-root users can use tools like 'ping'.
    # Without 'CAP_SETFCAP', the activation script's 'setcap' calls
    # fail silently and the wrappers have no file capabilities, so
    # non-root users get 'Operation not permitted' when trying to use
    # them. 'CAP_SETFCAP' is NOT in systemd-nspawn's default
    # capability set, so it must be added explicitly here. It is safe
    # to grant inside a user namespace: file capabilities set within
    # the namespace are only meaningful within that namespace.
    virtualisation.systemd-nspawn.options = [
      "--machine=${config.system.name}"
      "--bind-ro=/nix/store:/nix/store"
      "--capability=CAP_SETFCAP"

      # Send a READY=1 notification to a socket when the container is
      # fully booted. Requires systemd-machined, which is available on
      # a real host (but not in the Nix build sandbox).
      "--notify-ready=yes"
    ];

    system.build.nspawn =
      let
        # Reuse the upstream 'run-nspawn' helper verbatim. It builds the
        # network namespace, the veth pairs and the systemd-nspawn
        # invocation; only the option surface above it is replaced.

        # Todo: this script does not change ownership of the container's
        # network device to the conatainer's root user when uids are
        # remapped in the container. Feel free to download the nixpkgs
        # source code to understand how it currently works.
        run-nspawn = pkgs.callPackage
          "${nixpkgs}/nixos/modules/virtualisation/nspawn-container/run-nspawn"
          { };

        # The escaped command line for the named arguments consumed by
        # 'run-nspawn'. 'toCommandLineShellGNU' single-quotes its values,
        # which would prevent the shell from expanding environment
        # variables; only literal values are passed through it.
        commandLineOptions = lib.cli.toCommandLineShellGNU { } {
          container-name = config.system.name;
          root-dir = cfg.rootDir;
          interfaces-json = builtins.toJSON (lib.attrValues cfg.allInterfaces);
          init = "${config.system.build.toplevel}/init";
          cmdline-json = builtins.toJSON cfg.cmdline;
        };
      in
      pkgs.writers.writeDashBin "run-${config.system.name}-nspawn" ''
        exec ${lib.getExe run-nspawn} ${commandLineOptions} ${lib.escapeShellArgs config.virtualisation.systemd-nspawn.options} ${lib.concatStringsSep " " config.virtualisation.systemd-nspawn.bind-mounts} "$@"
      '';
  };
}
