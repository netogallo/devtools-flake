/**
This module allows defining development sandboxes that can be run
either as systemd-nspawn containers or as QEMU virtual machines,
selected per instance through 'virtualisation-mode'. A sandbox wraps
a NixOS configuration and provides an application ('devtools/<name>')
used to launch and manage it.

A sandbox is the generic container/VM host: it owns the networking
setup, the user account and the workspace share. Tools that wish to
run inside a sandbox (for example an 'opencode' instance) expose a
NixOS module that can be added to the sandbox through 'nixos-modules',
following the same pattern used by 'llm-agent' to consume
'llm-providers' in 'examples/flakeModule.nix'.

Each virtualisation technology lives in its own setup module: the
'systemd-nspawn' mode is implemented in 'sandbox/setup-nspawn.nix' and
the 'qemu' mode in 'sandbox/setup-qemu.nix'. Mode-specific options
(for example the nspawn '--private-users' mapping) are grouped under
the 'nspawn' option.
*/
top@{ self, inputs, lib, config, flake-parts-lib, ... }:
let
  inherit (lib) types mkOption;
  inherit (flake-parts-lib) mkPerSystemOption;
  flake-config = config;

  # The user that owns the container's home directory and the
  # workspace bind mount. Only the identifying attributes that are
  # expected to vary between setups are exposed; everything else
  # (the user name, the primary group, the wheel membership, the
  # polkit power-off rule in 'sandbox/polkit-poweroff.nix') is
  # hardcoded in the sandbox setup modules as it was in the original
  # 'opencode-container' implementation.
  user-spec = types.submodule {
    options = {
      uid = mkOption {
        type = types.ints.between 1 65534;
        default = 2000;
        description = ''
          The uid of the container's user.
        '';
      };

      gid = mkOption {
        type = types.ints.between 1 65534;
        default = 2000;
        description = ''
          The gid of the group named after the container's user.
        '';
      };

      hashedPassword = mkOption {
        type = types.str;
        default = "$y$j9T$Ij.zgsiQ9UbG805vuIjz0/$qiZCBxun/3VJrAic6AGusQTlX4VN2W.Mp4LrFPrFZ6B";
        description = ''
          The hashed password of the container's user. The default
          matches the password used by the 'llm-agent' virtual
          machines so that the same credentials work everywhere.
        '';
      };
    };
  };

  sandbox-spec = types.submodule {
    options = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Enable this sandbox instance. This triggers the creation of
          the application used to launch and manage the container.
        '';
      };

      # How the sandbox is run. 'systemd-nspawn' builds the sandbox as a
      # systemd-nspawn container (see sandbox/setup-nspawn.nix) while
      # 'qemu' builds it as a QEMU virtual machine
      # (see sandbox/setup-qemu.nix). The mode selects which setup
      # module is imported for the instance; mode-specific options
      # (for example the nspawn '--private-users' mapping, see 'nspawn')
      # are only consulted by the matching setup module.
      virtualisation-mode = mkOption {
        type = types.enum [ "qemu" "systemd-nspawn" ];
        default = "systemd-nspawn";
        description = ''
          How the sandbox is run. 'systemd-nspawn' builds the sandbox
          as a systemd-nspawn container; 'qemu' builds it as a QEMU
          virtual machine.
        '';
      };

      # Whether the sandbox's launch script should automatically set up
      # (and tear down) the host-side networking required by the
      # sandbox: the 'br<vlan>' bridge, ip forwarding and the
      # forwarding/masquerading firewall rules that ferry traffic
      # between the sandbox and the internet. The work is delegated to
      # the sandbox's setup script (see sandbox/setup.sh), which is
      # invoked with 'nat activate' before the container boots and
      # 'nat deactivate' on teardown.
      #
      # When disabled the launch script assumes the host-side
      # networking is managed externally: it neither creates the bridge
      # nor installs any firewall rule, so the bridge (and the
      # forwarding it relies on) must already exist when the container
      # boots. This is useful when several sandboxes share a bridge
      # managed by a single setup invocation, or when the host's
      # networking is orchestrated by an external tool (e.g. NixOS'
      # 'networking' module) and the sandbox must not mutate it.
      host-firewall-management = mkOption {
        type = types.submodule {
          options = {
            enable = mkOption {
              type = types.bool;
              default = true;
              description = ''
                Whether the sandbox's launch script automatically adds
                (and removes) the host-side networking required by the
                sandbox: the 'br<vlan>' bridge, ip forwarding and the
                forwarding/masquerading firewall rules used to ferry
                traffic to/from the sandbox and the internet. When
                enabled the launch script delegates the work to the
                sandbox's setup script (see sandbox/setup.sh) through
                'nat activate'/'nat deactivate'. When disabled the
                host-side networking must be managed externally.
              '';
            };
          };
        };
        default = { enable = true; };
        description = ''
          Configuration of the host-side networking management
          performed by the sandbox's launch script. When enabled, the
          launch script delegates the bridge, forwarding and firewall
          setup and teardown to the sandbox's setup script
          (see sandbox/setup.sh); when disabled, the host-side
          networking is expected to be managed externally.
        '';
      };

      packages = mkOption {
        type = types.functionTo (types.listOf types.package);
        default = ps: [ ];
        defaultText = lib.literalExpression "ps: [ ]";
        description = ''
          Packages available inside the container in addition to those
          contributed by the imported 'nixos-modules'. The option takes
          a function which receives the package set used to build the
          container and returns the list of packages to install.
        '';
      };

      # In 'systemd-nspawn' mode the host side of the vlan is a bridge
      # created by the 'nspawn-container' machinery. In 'qemu' mode the
      # qemu-vm nixos module does not create a host bridge (it defaults
      # to SLiRP userspace networking), so the launch script
      # 'sandbox/launch-qemu.sh' creates the 'br<vlan>' bridge before
      # starting the VM and tears it down after the VM exits. See the
      # matching 'node-number' option for the static ip assignment
      # scheme and 'port-forwarding' for exposing VM services on the
      # host.
      vlan = mkOption {
        type = types.ints.between 1 4094;
        default = 42;
        description = ''
          The vlan the sandbox is attached to through its network
          interface. The host side of the vlan is a bridge named
          'br<vlan>' which acts as the network gateway of the sandbox:
          in 'systemd-nspawn' mode it is created by the
          'nspawn-container' nixos module, in 'qemu' mode it is created
          by the launch script 'sandbox/launch-qemu.sh' before starting
          the VM. Sandboxes that run simultaneously must either be
          attached to different vlans or use different node numbers.
        '';
      };

      # Port forwarding is implemented in 'qemu' mode by the launch
      # script 'sandbox/launch-qemu.sh' through nft DNAT rules that
      # redirect connections to the host's port to the VM's address
      # (derived from 'vlan' and 'node-number'). The qemu-vm nixos
      # module only supports port forwarding through SLiRP's 'hostfwd',
      # which does not apply once the VM is attached to a bridge, so
      # the forwarding is done on the host instead. In 'systemd-nspawn'
      # mode the forwarding is handled by nspawn itself through its
      # '--port' option (added to the nspawn CLI in
      # 'sandbox/setup-nspawn.nix'), which installs the DNAT rules
      # natively and tears them down on shutdown, so the launch script
      # does not need to manage them.
      port-forwarding = mkOption {
        type = types.listOf (types.submodule {
          options = {
            host-port = mkOption {
              type = types.port;
              description = ''
                The port on the host that is forwarded to the sandbox.
              '';
            };

            guest-port = mkOption {
              type = types.port;
              description = ''
                The port on the sandbox that receives the forwarded
                connections.
              '';
            };

            protocol = mkOption {
              type = types.enum [ "tcp" "udp" ];
              default = "tcp";
              description = ''
                The protocol to forward.
              '';
            };
          };
        });
        default = [ ];
        description = ''
          Ports to forward from the host to the sandbox. In 'qemu' mode
          the forwarding is implemented through nft DNAT rules in
          'sandbox/launch-qemu.sh'; in 'systemd-nspawn' mode it is
          handled by nspawn's '--port' option (added to the nspawn CLI
          in 'sandbox/setup-nspawn.nix'), which requires private
          networking (provided by '--network-bridge'). Each entry
          forwards 'host-port' on the host to 'guest-port' on the
          sandbox over 'protocol'.
        '';
      };

      # In 'qemu' mode the launch script 'sandbox/launch-qemu.sh'
      # creates a tap interface attached to the 'br<vlan>' bridge and
      # passes it to the VM as its network interface. The VM sets the
      # static address '192.168.<vlan>.<node-number>/24' on that
      # interface through systemd-networked (see 'guest-module' in
      # 'sandbox/setup-qemu.nix'), mirroring the static ip assignment
      # scheme used by 'systemd-nspawn' (see 'sandbox/setup-nspawn.nix').
      node-number = mkOption {
        type = types.ints.between 1 253;
        default = 2;
        description = ''
          The number of the sandbox within its vlan, following the
          static ip assignment scheme shared with the
          'nspawn-container' module: the sandbox takes the address
          '192.168.<vlan>.<node-number>' while the host-side bridge
          takes '.254'. In 'qemu' mode the address is configured
          statically on the VM's network interface through
          systemd-networked (see 'guest-module' in
          'sandbox/setup-qemu.nix').
        '';
      };

      user = mkOption {
        type = user-spec;
        default = { };
        description = ''
          The container's user. Only the uid, gid and password are
          configurable; the user name ('nixos') and the rest of the
          account setup are hardcoded in the sandbox setup modules.
        '';
      };

      nixos-modules = mkOption {
        type = types.listOf types.deferredModule;
        default = [ ];
        description = ''
          Additional NixOS modules imported into the container's
          configuration. Use this to install tools that expose a NixOS
          module, for example an 'opencode' instance:
            nixos-modules = [
              config.development-tools.opencode.<name>.nixos-module
            ];
        '';
      };

      # systemd-nspawn's '--private-users' mapping hardens the
      # container by running it inside its own user namespace: every
      # uid/gid used inside the container is mapped to a distinct,
      # non-overlapping range of host uids/gids. The mapping starts at
      # 'nspawn.private-users.base-uid' and spans 65536 entries, so the
      # container's root (uid 0) maps to 'base-uid' on the host and the
      # container's user (see 'user.uid') maps to
      # 'base-uid + user.uid'.
      #
      # Only the base of the range is configurable; the size is fixed
      # at 65536, the default used by systemd-nspawn. The workspace
      # bind mount is remapped through bindfs in the launch script
      # (see sandbox/setup-nspawn.nix and sandbox/launch.sh) so that the
      # container's user sees the workspace as its own.
      #
      # These options are only consulted when 'virtualisation-mode' is
      # 'systemd-nspawn'.
      nspawn = mkOption {
        type = types.submodule {
          options = {
            private-users = mkOption {
              type = types.submodule {
                options = {
                  base-uid = mkOption {
                    type = types.ints.positive;
                    default = 31415;
                    description = ''
                      The base host uid used by systemd-nspawn's
                      '--private-users' uid/gid mapping. Container uids are
                      mapped to a 65536-entry range of host uids starting at
                      this value, so the container runs in its own user
                      namespace and is isolated from the host's users.
                    '';
                  };
                };
              };
              default = { };
              description = ''
                Configuration of the systemd-nspawn '--private-users' uid
                mapping used to harden the container.
              '';
            };
          };
        };
        default = { };
        description = ''
          Options specific to the 'systemd-nspawn' virtualisation mode.
          Only consulted when 'virtualisation-mode' is 'systemd-nspawn'.
        '';
      };

      # Options specific to the 'qemu' virtualisation mode. The QEMU
      # VM wraps the sandbox's NixOS configuration in a virtual machine
      # (see sandbox/setup-qemu.nix): the VM's resource sizing and the
      # location of its persistent state (the disk image) are qemu-specific
      # and only consulted when 'virtualisation-mode' is 'qemu'.
      #
      # The disk image would otherwise default to a path relative to the
      # directory the launcher is run from (qemu-vm.nix defaults
      # 'virtualisation.diskImage' to './<system>.qcow2'), which would
      # scatter the VM volume across whatever directory the user happens
      # to launch from. Pinning it under the stable configuration path
      # (see 'container-config' in sandbox/setup-qemu.nix) keeps the
      # volume alongside the rest of the instance's persistent state
      # (the workspace and home staging directories) so it survives
      # re-launches from a different directory.
      qemu = mkOption {
        type = types.submodule {
          options = {
            memory-size = mkOption {
              type = types.ints.positive;
              default = 1024 * 16;
              description = ''
                The amount of memory (in MiB) allocated to the QEMU virtual
                machine.
              '';
            };

            cores = mkOption {
              type = types.ints.positive;
              default = 8;
              description = ''
                The number of CPU cores allocated to the QEMU virtual machine.
              '';
            };

            disk-size = mkOption {
              type = types.ints.positive;
              default = 1024 * 16;
              description = ''
                The size of the disk drive connected to the VM.
              '';
            };
          };
        };
        default = { };
        description = ''
          Options specific to the 'qemu' virtualisation mode. Only consulted
          when 'virtualisation-mode' is 'qemu'.
        '';
      };
    };
  };

  perSystem = { pkgs, ... }:
  let
    to-sandbox = name: sandbox:
      let
        # Each virtualisation technology lives in its own setup module.
        # The module is selected by 'sandbox.virtualisation-mode' so that
        # mode-specific options and launch paths stay isolated.
        setup-module =
          if sandbox.virtualisation-mode == "qemu"
          then import ./setup-qemu.nix { sandbox-name = name; sandbox-config = sandbox; }
          else import ./setup-nspawn.nix { sandbox-name = name; sandbox-config = sandbox; };
      in
      {
        imports = [ setup-module ];
      }
    ;
    imports = lib.attrValues (
      lib.mapAttrs to-sandbox flake-config.development-tools.sandbox
    );
  in
  {
    inherit imports;
  };
in
{
  options = {
    development-tools.sandbox = mkOption {
      type = types.attrsOf sandbox-spec;
      description = ''
        Development sandboxes, each run as either a systemd-nspawn
        container or a QEMU virtual machine (selected per instance
        through 'virtualisation-mode'). Each attribute becomes an
        individual sandbox instance with its own application
        ('devtools/<name>').
      '';
      default = { };
    };
    perSystem = mkPerSystemOption perSystem;
  };
}
