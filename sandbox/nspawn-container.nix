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

The launcher invokes 'systemd-nspawn' directly instead of through
the upstream 'run-nspawn' helper, so that '--network-bridge' can be
used to create the container's network namespace inside its own user
namespace (see the note on 'system.build.nspawn' below). 'run-nspawn'
pre-created the network namespace as host root, which prevented a
user-namespaced container from administering its network device.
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
    #   * '--private-network' is not added here because the caller picks
    #     the networking mode: the host-launch module adds
    #     '--network-bridge=br<vlan>' (which implies '--network-veth' and
    #     private networking) so that systemd-nspawn creates the network
    #     namespace inside the container's user namespace (see the note
    #     on 'system.build.nspawn' below).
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

      # Bind the host's nix daemon socket directory into the container
      # so 'nix' inside the container can reach the host's nix-daemon.
      # The store itself is bind-mounted read-only below, so the
      # container cannot write to it directly; going through the daemon
      # (which runs as host root) is what lets the container update the
      # store. The socket lives at the default nix daemon socket path
      # ('/nix/var/nix/daemon-socket/socket'), so binding the directory
      # at the same path makes the host daemon reachable without any
      # per-container configuration. Read-only is sufficient: connecting
      # to a unix socket does not write to the filesystem.
      "--bind-ro=/nix/store:/nix/store"
      "--bind-ro=/nix/var/nix/daemon-socket:/nix/var/nix/daemon-socket"
      "--capability=CAP_SETFCAP"

      # Send a READY=1 notification to a socket when the container is
      # fully booted. Requires systemd-machined, which is available on
      # a real host (but not in the Nix build sandbox).
      "--notify-ready=yes"
    ];

    system.build.nspawn =
      let
        # The launcher invokes systemd-nspawn directly rather than through
        # the upstream 'run-nspawn' helper. 'run-nspawn' pre-creates the
        # container's network namespace with 'ip netns add' as host root,
        # which makes the namespace owned by the host's initial user
        # namespace. When the container is then run with
        # '--private-users=<base>:65536' (a child user namespace, see
        # 'sandbox.nspawn.private-users' in sandbox/config.nix), the
        # container's root (uid 0 in the child namespace) has no
        # 'CAP_NET_ADMIN' over that network namespace -- capabilities only
        # apply in the owning user namespace and its descendants, and the
        # host's initial user namespace is an ancestor, not a descendant.
        # As a result systemd-networkd inside the container could not bring
        # the veth interface up or assign its address ('Operation not
        # permitted').
        #
        # Network interfaces have no owning uid, so the device-permission
        # problem cannot be fixed by 'chown'ing the interface (unlike the
        # root filesystem, which the launcher chowns to the mapped range).
        # Instead the fix is to let systemd-nspawn create the network
        # namespace itself: when '--network-bridge=...' (which implies
        # '--network-veth' and sets private networking) is combined with
        # '--private-users', nspawn clones both 'CLONE_NEWNET' and
        # 'CLONE_NEWUSER' in a single 'clone()' call, so the new network
        # namespace is owned by the new (child) user namespace. The
        # container's root then has 'CAP_NET_ADMIN' over its own network
        # namespace and can manage the veth that nspawn created for it
        # (nspawn also retains 'CAP_NET_ADMIN' for the container in this
        # mode). '--network-bridge=br<vlan>' is added by the host-launch
        # module (see sandbox/setup-nspawn.nix); the launcher creates
        # 'br<vlan>' with the '.254' gateway address before booting (see
        # sandbox/launch.sh), replacing the bridge that 'run-nspawn' used
        # to create.
        #
        # The remaining duties of 'run-nspawn' are owned by the launcher:
        # the rootfs skeleton ('<rootDir>' and 'usr/bin') is pre-created
        # and chowned by 'sandbox/launch.sh', and the immutable bit on
        # 'var/empty' is cleared on teardown (also in 'launch.sh'). The
        # 'cmdline' option supplies kernel command-line arguments passed
        # to the container's init.
        nspawn = lib.getExe' config.virtualisation.systemd-nspawn.package "systemd-nspawn";
      in
      pkgs.writers.writeDashBin "run-${config.system.name}-nspawn" ''
        exec ${nspawn} \
          --directory=${lib.escapeShellArg cfg.rootDir} \
          ${lib.escapeShellArgs config.virtualisation.systemd-nspawn.options} \
          ${lib.concatStringsSep " " config.virtualisation.systemd-nspawn.bind-mounts} \
          ${lib.escapeShellArg "${config.system.build.toplevel}/init"} \
          ${lib.escapeShellArgs cfg.cmdline} \
          "$@"
      '';
  };
}
