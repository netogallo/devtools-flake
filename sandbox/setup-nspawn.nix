/**
This module is responsible for generating all the flake attributes
that result from a sandbox configuration when 'virtualisation-mode'
is 'systemd-nspawn': a 'devtools/<name>' application which manages
and launches a systemd-nspawn container running the NixOS
configuration defined below.

The directory the application is launched from is bind-mounted as
the container's workspace ('/home/nixos/workspace') and the 'nixos'
user logs in automatically on the console. The 'nixos' user can power
the container off without a password. The container's home directory
is kept outside of the root filesystem so that it survives container
rebuilds; the launch script ensures it exists before booting.

The application has two modes (the mode flags are parsed with
docopt):

  run               Boot the container.
  setup nat activate   Ensure the host is configured to run the
                    container: ip forwarding is active and the
                    firewall forwards (and masquerades) the
                    container's traffic between the container's
                    bridge and the system's network interfaces.
  setup nat deactivate Undo the configuration created by
                    'setup nat activate'.

Additional NixOS modules contributed by the tools that should run
inside the container are imported through 'sandbox.nixos-modules'
(see sandbox/config.nix).
*/
{
  sandbox-name,
  sandbox-config
}:
{
  config,
  lib,
  pkgs,
  nixpkgs,
  devtools-prelude,
  tikal-overlay,
  ...
}:
let
  inherit (lib) mkIf mkOption types;
  inherit (pkgs.tikal.prelude.template) template;
  inherit (devtools-prelude.get-config sandbox-name) source-config stable-config-path;

  # The system the container is built for; the application is
  # evaluated per system.
  host-system = pkgs.stdenv.hostPlatform.system;

  # Networking parameters, following the static ip assignment scheme
  # of the nspawn-container module (the host side of a vlan is a
  # bridge named 'br<vlan>' which plays the role of the network
  # gateway):
  #   container:  192.168.<vlan>.<node-number>/24
  #               2001:db8:<vlan>::<node-number>/64
  #   bridge:     192.168.<vlan>.254/24
  #               2001:db8:<vlan>::fe/64
  vlan = sandbox-config.vlan;
  node-number = sandbox-config.node-number;

  bridge = "br${toString vlan}";
  ipv4-subnet = "192.168.${toString vlan}.0/24";
  ipv6-subnet = "2001:db8:${toString vlan}::/64";

  # The gateway address the launch script assigns to 'br<vlan>' (the
  # container's default route points here). Mirrors 'bridge-ip' in
  # sandbox/setup-qemu.nix.
  bridge-ip = "192.168.${toString vlan}.254";

  # The static address the container takes on its 'host0' interface
  # (assigned by 'container-module'/'host-launch-module' below). Used to
  # build the port-forwarding DNAT ruleset loaded by the launch script,
  # mirroring 'vm-ip' in sandbox/setup-qemu.nix.
  container-ip = "192.168.${toString vlan}.${toString node-number}";

  # Public resolvers used by the container. They are reachable
  # through the forwarding/masquerading configured by the
  # 'setup nat activate' mode.
  dns-servers = [
    "1.1.1.1"
    "9.9.9.9"
  ];

  # The nft table that holds the port-forwarding DNAT rules installed by
  # the launch script, mirroring 'sandbox/setup-qemu.nix'. Namespaced
  # per sandbox instance so concurrent sandboxes do not collide and
  # teardown can flush the whole table.
  nft-table = "inet tikal-sandbox-${sandbox-name}";

  # The nft ruleset loaded by the launch script to forward the ports
  # configured through 'sandbox.port-forwarding' from the host to the
  # container. Unlike systemd-nspawn's own '--port' option (which is no
  # longer used, see the note on 'virtualisation.systemd-nspawn.options'
  # below), this installs DNAT rules in BOTH the 'prerouting' chain
  # (external inbound traffic to the host port) and the 'output' chain
  # (locally-generated traffic to '127.0.0.1' or any of the host's own
  # addresses). The 'output' rule is scoped to 'oifname "lo"' so it
  # only matches traffic destined to a local address (whose route goes
  # through the loopback interface) and does not hijack the host's
  # other outbound traffic to the same port on external hosts. The
  # reverse translation for reply traffic is handled automatically by
  # conntrack, and the forwarding itself is allowed by the iptables
  # FORWARD rules installed alongside. Built here (in Nix) so the launch
  # script only has to load it with 'nft -f -' after deleting any
  # previous instance of the table. Mirrors 'nft-forward-ruleset' in
  # sandbox/setup-qemu.nix, which uses the same scheme (with 'vm-ip'
  # instead of 'container-ip').
  nft-forward-ruleset = ''
    add table ${nft-table}
    add chain ${nft-table} prerouting { type nat hook prerouting priority dstnat; policy accept; }
    add chain ${nft-table} output { type nat hook output priority dstnat; policy accept; }
  '' + lib.concatMapStringsSep "\n" (rule: ''
    add rule ${nft-table} prerouting ${rule.protocol} dport ${toString rule.host-port} dnat to ${container-ip}:${toString rule.guest-port}
    add rule ${nft-table} output oifname "lo" ${rule.protocol} dport ${toString rule.host-port} dnat to ${container-ip}:${toString rule.guest-port}
  '') sandbox-config.port-forwarding;

  # This hack will definetely earn me prision time, but I have no choice.
  # The goal is to have the root filesystem of the container to reside
  # in the devtools configuration directory under this tool's directory.
  # The fool might believe this can be achived by simply setting the 'virtualisation.rootDir'
  # of the container to the desired path. Unfortunately, this dosen't work because
  # nixpkgs is using the 'toCommandLineShellGNU' function to construct the 'systemd-nspawn'
  # invokation, which results in all parameters passed to the shell using single quotes
  # (ie. systemd-nspawn --rootDir '<virtualisation.rootDir>'). When this is done, variables
  # are not expanded so there is no way to reference the desired directory as it relies in
  # the "$HOME" variable.
  container-config = stable-config-path;
  container-root-dir = "${container-config}/root";

  # The workspace is exposed to the container through a bindfs mount
  # (see sandbox/launch.sh) at this directory, which is then
  # bind-mounted into the container as 'workspace-root'. bindfs is
  # used instead of a plain bind so that the host user owning the
  # launch directory can be remapped to the container's private user
  # (see 'private-users-base' below) through bindfs' '--map' option.
  container-workspace-dir = "${container-config}/workspace";

  # The container's home directory is kept outside of the root
  # filesystem so that it survives container rebuilds. The launch
  # script ensures it exists before booting (see 'launch-sandbox').
  container-home-dir = "${container-config}/home";

  # The container's user. Only the uid, gid and password are
  # configurable (see sandbox/config.nix); the user name and the rest
  # of the account setup are hardcoded here as they were in the
  # original 'opencode-container' implementation.
  user = sandbox-config.user;
  user-name = "nixos";

  # The base of the '--private-users' uid mapping (see
  # 'sandbox.nspawn.private-users' in sandbox/config.nix). The
  # container's root (uid 0) maps to the host uid
  # 'private-users-base'; the container's user (uid 'user.uid') maps
  # to the host uid 'private-users-base + user.uid'; the launch
  # script uses this mapped uid to remap the workspace through
  # bindfs and to chown the persistent home directory so that the
  # container's user owns both inside the user namespace.
  private-users-base = sandbox-config.nspawn.private-users.base-uid;
  mapped-user-uid = private-users-base + user.uid;
  mapped-user-gid = private-users-base + user.gid;

  workspace-root = "/var/workspace";

  # The portable part of the container's NixOS configuration: the
  # user account, the console autologin, the polkit power-off rule
  # (imported from the shared 'sandbox/polkit-poweroff.nix'), the
  # installed packages, the hostname and the networking setup
  # (eth1 vlan, static addresses, dns).
  #
  # This module is deliberately independent of the nspawn wrapping
  # (it does not import the 'nspawn-container' module, nor does it set
  # 'virtualisation.rootDir' or 'virtualisation.systemd-nspawn.options'):
  # those are host-launch specifics provided by the real build below
  # and, in tests, by the NixOS test framework's 'containers.<name>'
  # machinery. Keeping the portable config separate allows the same
  # module to be imported both by the real container and by the
  # integration test, so the test exercises the actual container
  # configuration rather than a re-implementation.
  container-module = { config, pkgs, ... }:
  let
    # All network interfaces defined for the container (see
    # guest-networking-options.nix); the address configuration
    # below is derived from these definitions.
    all-interfaces = config.virtualisation.allInterfaces;
  in
  {
    # The polkit rule that lets the 'wheel' group power the container
    # off without authenticating is shared with the 'qemu' setup
    # module (see sandbox/polkit-poweroff.nix) so it lives in a
    # single place.
    imports = [ ./polkit-poweroff.nix ];

    # The container name determines the machine name given to
    # systemd-nspawn, the name of the network namespace and the
    # default root directory ('./<name>-root'); it is unique
    # per configured container instance.
    networking.hostName = sandbox-name;

    # Packages configured by the instance plus any contributed
    # by the imported 'nixos-modules'. The option function
    # receives the package set of the container, so the
    # configuration does not rely on a nixpkgs instance of its
    # own.
    environment.systemPackages = sandbox-config.packages pkgs;

    users.users.${user-name} = {
      group = "users";
      extraGroups = [ "wheel" ];
      isNormalUser = true;
      inherit (user) hashedPassword uid;
    };
    users.groups.${user-name} = {
      inherit (user) gid;
    };
    services.getty.autologinUser = user-name;

    # 'poweroff' is authorized through polkit (see the shared
    # 'sandbox/polkit-poweroff.nix' imported above): without that
    # rule, a non-root user would be required to authenticate.

    # Attach 'eth1' to the configured vlan. Addresses are
    # assigned manually below.
    virtualisation.interfaces.eth1 = {
      inherit vlan;
      assignIP = false;
    };

    networking.useHostResolvConf = false;
    services.resolved.enable = true;

    nix.settings.experimental-features = [ "flakes" "nix-command" ];

    # The addresses are configured statically; do not let
    # dhcpcd touch the interfaces.
    networking.useDHCP = false;

    # Open the container's firewall for the ports forwarded from the
    # host (see 'port-forwarding' in sandbox/config.nix). systemd-nspawn
    # DNATs inbound connections to the container's address, but the
    # DNATed traffic still traverses the container's own NixOS firewall
    # (the 'nixos-fw' INPUT chain), which drops it unless the
    # 'guest-port' is explicitly allowed. Mirror the 'guest-port' of
    # each forwarding entry into 'allowedTCPPorts'/'allowedUDPPorts' so
    # the forwarded traffic reaches the listening service without
    # forcing the user to disable the container's firewall. Mirrors the
    # same configuration in 'sandbox/setup-qemu.nix'.
    networking.firewall.allowedTCPPorts =
      lib.map (rule: rule.guest-port)
        (lib.filter (rule: rule.protocol == "tcp") sandbox-config.port-forwarding);
    networking.firewall.allowedUDPPorts =
      lib.map (rule: rule.guest-port)
        (lib.filter (rule: rule.protocol == "udp") sandbox-config.port-forwarding);

    # Grant the container's 'nixos' user 'CAP_NET_RAW' through a
    # NixOS security wrapper so that 'ping' (which uses SOCK_RAW
    # sockets) works for non-root users. The wrapper is a copy of
    # the 'ping' binary with 'cap_net_raw+ep' set via 'setcap' during
    # activation; this requires the container's root to have
    # 'CAP_SETFCAP', which is granted by the local nspawn-container
    # module (see sandbox/nspawn-container.nix). Without this, 'ping'
    # fails with 'Operation not permitted' for the 'nixos' user
    # because raw sockets require 'CAP_NET_RAW', which is only in
    # systemd-nspawn's default capability set for the container's
    # root (uid 0 in the namespace), not for regular users.
    security.wrappers.ping = {
      owner = "root";
      group = "root";
      capabilities = "cap_net_raw+ep";
      source = "${pkgs.iputils.out}/bin/ping";
    };

    systemd.network = {
      enable = true;

      # Address configuration derived from the vlans of the
      # defined interfaces (see the scheme above).
      networks = lib.mapAttrs
        (name: iface: {
          enable = true;
          matchConfig.Name = name;
          dns = dns-servers;
          addresses = [
            {
              Address = "192.168.${toString iface.vlan}.${toString node-number}/24";
            }
          ];
          routes = [
            {
              Gateway = "192.168.${toString iface.vlan}.254";
            }
          ];
        })
        all-interfaces;
    };
  };

  # Host-launch specifics that only apply to the real (non-test)
  # container: the target platform, the root directory of the
  # container's filesystem and the bind mounts that expose the user's
  # persistent home and the launch directory as the workspace. The
  # NixOS test framework provides its own root directory and nspawn
  # options for test containers, so these are not part of
  # 'container-module'.
  #
  # The container is launched with '--private-users=<base>:65536' so
  # that it runs inside its own user namespace, mapping container uids
  # to a host range starting at 'private-users-base' (see
  # 'sandbox.nspawn.private-users' in sandbox/config.nix). The local
  # nspawn-container module does not add '--private-users=no' (unlike
  # the upstream module), so the value set in 'host-launch-module'
  # below is honored without having to strip a default out of the
  # generated script. The test path does not import this module and
  # keeps the build-sandbox default.
  #
  # Networking uses '--network-bridge=br<vlan>' (which implies
  # '--network-veth' and private networking). Combined with
  # '--private-users', systemd-nspawn creates the network namespace
  # inside the container's user namespace (cloning 'CLONE_NEWNET' and
  # 'CLONE_NEWUSER' together), so the container's root has
  # 'CAP_NET_ADMIN' over its own network namespace and can manage the
  # veth that nspawn creates for it. This replaces the upstream
  # 'run-nspawn' helper, which pre-created the network namespace as
  # host root (owned by the host's initial user namespace) and thus
  # denied the user-namespaced container any network administration.
  # The bridge 'br<vlan>' with the '.254' gateway address is created
  # by the launch script before booting (see sandbox/launch.sh).
  host-launch-module = {
    nixpkgs.hostPlatform = host-system;

    # Apply the tikal-prelude overlay to the container's own nixpkgs
    # instance so that 'pkgs.tikal' is available to every NixOS module
    # imported into the sandbox (through 'nixos-modules'), mirroring
    # the overlay applied at the flake level (see flakeModule.nix).
    # Without this, any module referencing 'pkgs.tikal' (for example
    # the python 'nixos-module', which uses 'tikal.prelude.template'
    # to build its launcher) would fail to evaluate inside the real
    # container.
    #
    # This is only needed on the real launch path: 'nixosSystem'
    # below builds the container's pkgs from 'nixpkgs.overlays', which
    # is writable here (the regular nixpkgs module is used). The NixOS
    # test framework, in contrast, provides the container's pkgs
    # through 'node.pkgs' (already built with the overlay from the
    # flake's perSystem pkgs) and marks 'nixpkgs.overlays' read-only,
    # so the overlay must not be set from 'container-module' (which is
    # shared between both paths).
    nixpkgs.overlays = [ tikal-overlay ];

    # The container's root filesystem lives in the devtools
    # configuration directory (see the note on 'container-config'
    # above for why this path is used).
    virtualisation.rootDir = container-root-dir;

    # Bind the persistent home directory (outside of the root
    # filesystem) as the user's home and the bindfs-mounted workspace
    # (see 'container-workspace-dir') as the user's workspace. The
    # workspace bind takes precedence over the home bind for that
    # subtree. The workspace directory is a bindfs mount created by
    # the launch script (see sandbox/launch.sh) which remaps the host
    # user owning the launch directory to the container's mapped user
    # so that, combined with '--private-users' below, the workspace
    # appears owned by the container's user inside the container.
    #
    # The bind mounts are declared through the local nspawn-container
    # module's 'bind-mounts' option (see sandbox/nspawn-container.nix)
    # rather than 'virtualisation.systemd-nspawn.options' so that the
    # host paths are emitted unescaped into the launcher script and
    # environment variables are expanded by the shell at runtime.
    virtualisation.systemd-nspawn.bind-mounts = [
      "--bind=${container-home-dir}:/home/${user-name}"
      "--bind=${container-workspace-dir}:${workspace-root}"
    ];
    virtualisation.systemd-nspawn.options = [
      # Run the container inside its own user namespace, mapping
      # container uids to a 65536-entry host range starting at
      # 'private-users-base'. The local nspawn-container module does
      # not add '--private-users=no' (unlike the upstream module), so
      # this value is honored without having to strip a default out of
      # the generated script.
      "--private-users=${toString private-users-base}:65536"

      # Attach the container to the 'br<vlan>' bridge through a veth
      # pair that systemd-nspawn creates. '--network-bridge' implies
      # '--network-veth' and private networking; combined with
      # '--private-users' above, nspawn creates the network namespace
      # inside the container's user namespace so its root can
      # administer the interface (see the note on 'host-launch-module'
      # above). The bridge is created by the launch script (see
      # sandbox/launch.sh) before the container boots. The
      # container-side interface is named 'host0' by nspawn, which the
      # networkd configuration below is matched against.
      "--network-bridge=${bridge}"
    ];

    # Note: port forwarding is NOT implemented through systemd-nspawn's
    # own '--port' option here. nspawn's '--port' installs DNAT rules
    # through nftables (in the 'io.systemd.nat' table) in a 'prerouting'
    # chain and an 'output' chain, but its 'output' rule explicitly
    # excludes '127.0.0.1/8' (see sd_nfnl_message_new_dnat_rule_out in
    # systemd's firewall-util.c). As a result connections to
    # '127.0.0.1:<host-port>' on the host itself are never forwarded to
    # the container (the SYN matches no listener and the host replies
    # with RST, i.e. 'Connection refused'), even though connections to
    # the container's direct IP work. That breaks the Docker-style
    # 'forward localhost on the host' expectation users have of
    # 'port-forwarding'. Instead, the launch script installs its own nft
    # DNAT rules (built in 'nft-forward-ruleset' above) in BOTH the
    # 'prerouting' and the 'output' chains, with the 'output' rule
    # scoped to 'oifname "lo"' so it covers '127.0.0.1' (and the host's
    # own addresses) without hijacking the host's other outbound traffic
    # to the same port. See sandbox/launch.sh and the matching
    # implementation in 'sandbox/launch-qemu.sh' (which uses the same
    # scheme).

    # With '--network-bridge' systemd-nspawn names the container-side
    # veth 'host0' (the upstream 'run-nspawn' path named it after the
    # 'virtualisation.interfaces' key, 'eth1'). 'container-module'
    # configures systemd-networkd against that 'eth1' name, which does
    # not exist on the real launch path, so override the network
    # definition here to match 'host0' with the same static address
    # scheme. 'mkForce' replaces the 'eth1' entry from
    # 'container-module'; the test path is unaffected because it does
    # not import 'host-launch-module' and keeps the 'eth1' match.
    systemd.network.networks = lib.mkForce {
      "10-host0" = {
        enable = true;
        matchConfig.Name = "host0";
        dns = dns-servers;
        addresses = [
          {
            Address = "192.168.${toString vlan}.${toString node-number}/24";
          }
        ];
        routes = [
          {
            Gateway = "192.168.${toString vlan}.254";
          }
        ];
      };
    };

    # Drop the user into the workspace on login. 'loginShellInit'
    # is sourced from '/etc/profile' by login shells (the console
    # autologin spawns a login shell), so the user lands in the
    # bind-mounted launch directory rather than in the persistent
    # home. The rule is scoped to the sandbox user so root (or any
    # other account) is unaffected. The 'cd' is best-effort: if the
    # workspace is not mounted (e.g. a manual login outside of the
    # launch path) the shell stays in the home directory.
    programs.bash.loginShellInit = ''
      if [ "$(id -un)" = "${user-name}" ]; then
        cd "${workspace-root}" 2>/dev/null || true
      fi
    '';
  };

  nixos = nixpkgs.lib.nixosSystem {
    modules = [
      # A local replacement for the upstream 'nspawn-container' module
      # (see sandbox/nspawn-container.nix). Unlike the upstream
      # module, it does not force '--private-users=no' (so the
      # configuration can run the container inside its own user
      # namespace) and it exposes a 'bind-mounts' option whose values
      # are emitted unescaped into the launcher script so that
      # environment variables (for example '$HOME') are expanded by
      # the shell at runtime.
      (import ./nspawn-container.nix { inherit nixpkgs; })

      "${nixpkgs}/nixos/modules/virtualisation/guest-networking-options.nix"
      container-module
      host-launch-module
    ] ++ sandbox-config.nixos-modules;
  };

  # The nat setup helper. It is not exposed as an app on its own; the
  # launcher invokes it through 'setup nat <activate|deactivate>'. It
  # is a 'writeShellApplication' (a directory with 'bin/<name>'), so
  # it is referenced by absolute path inside the launcher script rather
  # than as an 'app.program' (which must be a single store path).
  setup-sandbox = pkgs.writeShellApplication {
    name = "setup-${sandbox-name}";
    runtimeInputs = with pkgs; [
      coreutils
      docopts
    ];
    meta.description = "Setup scripts for the '${sandbox-name}' sandbox container.";
    text = template ./setup.sh {
      inherit sandbox-name bridge ipv4-subnet;
    };
  };
  setup-app = lib.getExe setup-sandbox;

  # The launcher is a 'writeScript' (its store path is the executable
  # itself) so that 'app.program = "${launch-sandbox}"' is a valid
  # single-path placeholder, matching the pattern used by the
  # 'lite-llm' and 'llm-agent' apps. Runtime tools are referenced by
  # absolute store path inside the script instead of through
  # 'runtimeInputs' (which is a 'writeShellApplication' feature).
  #
  # The script body is kept in a separate file ('launch.sh') and
  # instantiated with the 'template' function, following the same
  # pattern used by 'setup-sandbox' above. Only the placeholders
  # listed below are substituted; the script must therefore avoid
  # shell '${var}' braces for any variable that is not a template key
  # (use '$var' instead).
  launch-sandbox = pkgs.writeScript "launch-${sandbox-name}" (template ./launch.sh {
    inherit
      sandbox-name
      bridge
      container-home-dir
      container-root-dir
      container-workspace-dir
      source-config
      setup-app
      ipv4-subnet
      bridge-ip
      nft-table
      nft-forward-ruleset
      ;
    # Template substitution requires strings; the mapped uid/gid are
    # integers (see 'mapped-user-uid'/'mapped-user-gid' above) so they
    # are converted here.
    mapped-user-uid = toString mapped-user-uid;
    mapped-user-gid = toString mapped-user-gid;
    # The base of the '--private-users' uid mapping; the container's
    # root (uid 0) maps to this host uid, so the launcher chowns the
    # root filesystem to it before booting (see sandbox/launch.sh).
    private-users-base = toString private-users-base;
    bash = pkgs.bash;
    docopts = pkgs.docopts;

    nspawn = lib.getExe nixos.config.system.build.nspawn;
    # bindfs and fusermount are pulled from nixpkgs (rather than looked
    # up on the host PATH) so the launcher is self-contained and does
    # not depend on the host having fuse/bindfs installed. 'fusermount3'
    # matches the fuse3 backend used by bindfs.
    bindfs = "${pkgs.bindfs}/bin/bindfs";
    fusermount = lib.getExe' pkgs.fuse3 "fusermount3";
    mountpoint = lib.getExe' pkgs.util-linux "mountpoint";
    # Network setup tools, pulled from nixpkgs so the launcher is
    # self-contained (mirroring 'sandbox/launch-qemu.sh'). 'ip' creates
    # the bridge and assigns its gateway address (replacing the bridge
    # that the upstream 'run-nspawn' helper used to create);
    # 'iptables' installs the forwarding/masquerading rules (mirroring
    # 'sandbox/setup.sh'); 'nft' loads the port-forwarding DNAT ruleset
    # (built in 'nft-forward-ruleset' above, mirroring
    # 'sandbox/launch-qemu.sh'); 'sysctl' enables ip forwarding. 'chattr'
    # clears the immutable bit on 'var/empty' on teardown, replacing
    # the cleanup 'run-nspawn' did so the root directory can be removed.
    ip = lib.getExe' pkgs.iproute2 "ip";
    iptables = lib.getExe' pkgs.iptables "iptables";
    nft = lib.getExe' pkgs.nftables "nft";
    sysctl = lib.getExe' pkgs.procps "sysctl";
    chattr = lib.getExe' pkgs.e2fsprogs "chattr";
  });

  # Integration test: boot the sandbox container inside a NixOS test
  # VM and verify it reaches 'multi-user.target' and shuts down
  # cleanly. The test uses the NixOS test framework's 'containers'
  # support, which wraps 'container-module' with the same
  # nspawn-container machinery used by the real launch path; the same
  # 'nixos-modules' (e.g. an opencode configuration) are imported, so
  # the test exercises the actual container configuration.
  #
  # The test driver exposes each container as a Python variable named
  # after the 'pythonized' container name (non-identifier characters
  # such as '-' become '_'), so the variable name used in the test
  # script is derived from 'sandbox-name' the same way.
  machine-var = lib.stringAsChars
    (c: if builtins.match "[A-Za-z0-9_]" c != null then c else "_")
    sandbox-name;

  # The host-side directory bind-mounted into the container as the
  # workspace during the integration test. Kept under /tmp so it is
  # writable in the build sandbox.
  workspace-host-dir = "/tmp/sandbox-${sandbox-name}-workspace";

  sandbox-test = pkgs.testers.runNixOSTest {
    name = "sandbox-${sandbox-name}";
    containers.${sandbox-name} = {
      imports = [ container-module ] ++ sandbox-config.nixos-modules;
      config = {
        nix.settings = {
          system-features = [ "uid-range" ];
          auto-allocate-uids = true;
          experimental-features = [
            "auto-allocate-uids"
            "nix-command"
            "cgroups"
          ];
        };
        # Bind a host directory as the container's workspace so the
        # writability check below exercises the same path the real
        # launch exposes ('workspace-root' = /var/workspace). The host
        # directory is created by the test script (see 'testScript')
        # before the container boots. The test path runs with
        # '--private-users=no' (the nspawn-container build-sandbox
        # default), so no uid remapping is done here; the directory is
        # made world-writable so the container's 'nixos' user (uid
        # 'user.uid') can write to it regardless of the host uid that
        # owns it.
        virtualisation.systemd-nspawn.options = [
          "--bind=${workspace-host-dir}:${workspace-root}"
        ];
      };
    };
    testScript = ''
      import os

      # Create the host-side workspace directory before the container
      # boots, so the bind mount above has a target. World-writable so
      # the container's 'nixos' user can write to it under the test
      # path's '--private-users=no' mapping.
      os.makedirs("${workspace-host-dir}", exist_ok=True)
      os.chmod("${workspace-host-dir}", 0o777)

      ${machine-var}.start()
      with subtest("the sandbox container boots to multi-user.target"):
          ${machine-var}.wait_for_unit("multi-user.target")
      with subtest("the workspace directory is writable by the container user"):
          # 'runuser' runs the command as the 'nixos' user, verifying
          # that the workspace bind mount is writable by the account
          # that actually uses it inside the container.
          ${machine-var}.succeed("runuser -u ${user-name} -- touch ${workspace-root}/probe")
          ${machine-var}.succeed("test -f ${workspace-root}/probe")
      with subtest("the sandbox container shuts down cleanly"):
          ${machine-var}.shutdown()
    '';
  };
in
{
  config.apps."devtools/${sandbox-name}" = mkIf sandbox-config.enable {
    type = "app";
    program = "${launch-sandbox}";
    meta.description = "Launch and manage the '${sandbox-name}' sandbox container.";
  };

  config.checks."tests/devtools/${sandbox-name}" = mkIf sandbox-config.enable sandbox-test;
}
