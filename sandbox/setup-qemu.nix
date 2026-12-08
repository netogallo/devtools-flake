/**
This module is responsible for generating all the flake attributes
that result from a sandbox configuration when 'virtualisation-mode'
is 'qemu': a 'devtools/<name>' application which launches a QEMU
virtual machine running the NixOS configuration defined below.

The directory the application is launched from is shared with the VM
as the workspace ('/var/workspace') through a virtiofs mount (the
share mechanism used by qemu-vm.nix on Linux hosts). The 'nixos'
user logs in automatically on the serial console and can power the
VM off without a password.

Unlike the 'systemd-nspawn' path (see sandbox/setup-nspawn.nix),
where the container's root filesystem is kept on the host and
persists across boots, the QEMU VM uses qemu-vm.nix's default
ephemeral root image: the system is rebuilt from the NixOS
configuration on every boot. Only the workspace (the host directory
the launcher is run from) and the user's home directory persist, both
through virtiofs shares backed by directories under the stable
configuration path.

The workspace share uses the same uid-remapping trick as the nspawn
path: the launch script bindfs-mounts the launch directory to a stable
staging path ('container-workspace-dir') remapping the host user's
uid to the VM user's uid, and the VM reads that staging directory over
virtiofs (the VM is run as root so that virtiofsd honors the VM user's
uid against the bindfs-mounted tree). This makes the workspace appear
owned by the VM's user inside the VM while files created there are
stored on the host as the launching user.

The VM is attached to a host bridge ('br<vlan>', see 'vlan' in
sandbox/config.nix) through a tap interface created by the launch
script (see sandbox/launch-qemu.sh): qemu-vm.nix's default userspace
(SLiRP) networking is replaced with a tap netdev so the VM sits on the
same '192.168.<vlan>.0/24' subnet used by the 'systemd-nspawn' mode.
The VM takes the static address '192.168.<vlan>.<node-number>/24' with
the bridge as its gateway; the launch script enables ip forwarding and
masquerades the subnet so the VM retains internet access. Port
forwarding from the host to the VM is set up through nft in the launch
script (see 'port-forwarding' in sandbox/config.nix).

Additional NixOS modules contributed by the tools that should run
inside the VM are imported through 'sandbox.nixos-modules'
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
  inherit (lib) mkIf;
  inherit (pkgs.tikal.prelude.template) template;
  inherit (devtools-prelude.get-config sandbox-name) source-config stable-config-path;

  # The system the VM is built for; the application is evaluated per
  # system.
  host-system = pkgs.stdenv.hostPlatform.system;

  # The workspace is exposed to the VM through a bindfs mount (see
  # sandbox/launch-qemu.sh) at this directory, which is then shared
  # into the VM as 'workspace-root' through a virtiofs mount. bindfs
  # is used instead of sharing the launch directory directly so that
  # the host user owning the launch directory can be remapped to the
  # VM user's uid (see 'vm-user-uid' below) through bindfs' '--map'
  # option, mirroring the nspawn launch path.
  container-config = stable-config-path;
  container-workspace-dir = "${container-config}/workspace";

  # The VM's home directory is kept outside of the ephemeral root
  # image (under the stable configuration path) so that it survives
  # re-creating the virtual machine, mirroring the nspawn path (see
  # 'container-home-dir' in sandbox/setup-nspawn.nix). The directory is
  # shared into the VM as '/home' through a virtiofs mount (see
  # 'host-launch-module' and the 'home-tag' below); the launch script
  # pre-creates '/home/<user>' inside it and chowns it to the VM user
  # (see sandbox/launch-qemu.sh) so that the account owns its own home
  # and can read and write it.
  container-home-dir = "${container-config}/home";

  # The VM's user. Only the uid, gid and password are configurable
  # (see sandbox/config.nix); the user name and the rest of the
  # account setup are hardcoded here, mirroring the nspawn path.
  user = sandbox-config.user;
  user-name = "nixos";

  # The uid the VM's user has inside the VM. Unlike the nspawn path
  # there is no '--private-users' host uid mapping, so the VM user's
  # uid is just 'user.uid'. The launch script remaps the host user's
  # uid to this value through bindfs so that the virtiofs share
  # appears owned by the VM user inside the VM.
  vm-user-uid = user.uid;
  vm-user-gid = user.gid;

  workspace-root = "/var/workspace";

  # The virtiofs mount tag used to share the workspace into the VM.
  # The host side (the bindfs-mounted staging directory) is exposed
  # with this tag and mounted at 'workspace-root' by the generated
  # 'fileSystems' entry (see qemu-vm.nix's 'sharedDirectories').
  workspace-tag = "workspace";

  # The mountpoint of the persistent home share inside the VM. The
  # whole '/home' tree is shared (rather than just '/home/<user>')
  # so that any additional accounts or per-user state the VM may grow
  # also persist; the launch script creates the '/home/<user>'
  # subdirectory and sets its ownership before booting.
  home-root = "/home";

  # The virtiofs mount tag used to share the persistent home
  # directory into the VM, mirroring 'workspace-tag'.
  home-tag = "home";

  # Networking parameters, following the static ip assignment scheme
  # shared with the 'systemd-nspawn' mode (see 'sandbox/setup-nspawn.nix'):
  # the host side of the vlan is a bridge named 'br<vlan>' which plays
  # the role of the network gateway, and the VM takes
  # '192.168.<vlan>.<node-number>/24' on its (sole) network interface.
  #   VM:      192.168.<vlan>.<node-number>/24
  #   bridge:  192.168.<vlan>.254/24
  vlan = sandbox-config.vlan;
  node-number = sandbox-config.node-number;

  bridge = "br${toString vlan}";
  ipv4-subnet = "192.168.${toString vlan}.0/24";
  vm-ip = "192.168.${toString vlan}.${toString node-number}";
  bridge-ip = "192.168.${toString vlan}.254";

  # The host-side tap interface the VM is attached through. Named from
  # the vlan and node number so simultaneous VMs on the same vlan get
  # distinct taps on the shared bridge. Created and attached to the
  # bridge by the launch script (see 'sandbox/launch-qemu.sh') before
  # the VM boots.
  tap-iface = "tap${toString vlan}n${toString node-number}";

  # Public resolvers used by the VM, reached through the forwarding and
  # masquerading configured by the launch script. The same list is used
  # by the 'systemd-nspawn' mode (see 'sandbox/setup-nspawn.nix').
  dns-servers = [
    "1.1.1.1"
    "9.9.9.9"
  ];

  # The nft table that holds the port-forwarding DNAT rules installed by
  # the launch script. Namespaced per sandbox instance so concurrent
  # sandboxes do not collide and teardown can flush the whole table.
  nft-table = "inet tikal-sandbox-${sandbox-name}";

  # The nft ruleset loaded by the launch script to forward the ports
  # configured through 'sandbox.port-forwarding' from the host to the
  # VM. Each rule DNATs connections to the host port to the VM's
  # address and guest port; the reverse translation for reply traffic
  # is handled automatically by conntrack, and the forwarding itself is
  # allowed by the iptables FORWARD rules installed alongside. Built
  # here (in Nix) so the launch script only has to load it with
  # 'nft -f -' after deleting any previous instance of the table.
  #
  # DNAT rules are installed in BOTH the 'prerouting' chain (external
  # inbound traffic to the host port) and the 'output' chain
  # (locally-generated traffic to '127.0.0.1' or any of the host's own
  # addresses, scoped to 'oifname "lo"' so the host's other outbound
  # traffic to the same port is not hijacked). Without the 'output'
  # chain, 'wget 127.0.0.1:<host-port>' on the host would reach no
  # listener and fail with 'Connection refused', since locally-generated
  # traffic does not traverse 'prerouting'. The same scheme is used by
  # the 'systemd-nspawn' path (see 'nft-forward-ruleset' in
  # sandbox/setup-nspawn.nix).
  nft-forward-ruleset = ''
    add table ${nft-table}
    add chain ${nft-table} prerouting { type nat hook prerouting priority dstnat; policy accept; }
    add chain ${nft-table} output { type nat hook output priority dstnat; policy accept; }
  '' + lib.concatMapStringsSep "\n" (rule: ''
    add rule ${nft-table} prerouting ${rule.protocol} dport ${toString rule.host-port} dnat to ${vm-ip}:${toString rule.guest-port}
    add rule ${nft-table} output oifname "lo" ${rule.protocol} dport ${toString rule.host-port} dnat to ${vm-ip}:${toString rule.guest-port}
  '') sandbox-config.port-forwarding;

  # The portable part of the VM's NixOS configuration: the user
  # account, the serial-console autologin, the polkit power-off rule,
  # the installed packages, the hostname and the networking setup
  # (eth0 static address on the 'br<vlan>' bridge, default route and
  # dns). The VM's network interface is the tap device created by the
  # launch script and passed to qemu through the tap netdev configured
  # in 'host-launch-module' below; the address configuration follows
  # the static ip assignment scheme shared with the 'systemd-nspawn'
  # mode (see 'sandbox/setup-nspawn.nix').
  #
  # This module is deliberately independent of the qemu-vm wrapping
  # (it does not import 'qemu-vm.nix', nor does it set
  # 'virtualisation.sharedDirectories' or
  # 'virtualisation.qemu.networkingOptions'): those are host-launch
  # specifics provided by 'host-launch-module' below and, in tests,
  # by the NixOS test framework's node machinery. Keeping the
  # portable config separate allows the same module to be imported
  # both by the real VM and by the integration test, so the test
  # exercises the actual guest configuration rather than a
  # re-implementation.
  guest-module = { ... }: {
    # The polkit rule that lets the 'wheel' group power the VM off
    # without authenticating is shared with the 'systemd-nspawn'
    # setup module (see sandbox/polkit-poweroff.nix) so it lives in a
    # single place.
    imports = [ ./polkit-poweroff.nix ];

    # The hostname identifies the sandbox instance.
    networking.hostName = sandbox-name;

    nix.settings = {
      auto-allocate-uids = true;
      experimental-features = [ "nix-command" "flakes" "auto-allocate-uids" "cgroups" ];
      system-features = [ "uid-range" ];
    };

    # Packages configured by the instance plus any contributed by
    # the imported 'nixos-modules'. The option function receives the
    # package set of the VM, so the configuration does not rely on a
    # nixpkgs instance of its own.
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

    # 'services.getty.autologinUser' is applied to every getty
    # instance (including the serial getty spawned on the kernel
    # console, see nixpkgs' services/ttys/getty.nix), so the user
    # lands in the workspace automatically on the serial console
    # (qemu-vm.nix runs headless with 'console=ttyS0').
    services.getty.autologinUser = user-name;

    # The VM is attached to the 'br<vlan>' bridge through the tap
    # interface created by the launch script (see
    # 'sandbox/launch-qemu.sh') and exposed to the VM through the tap
    # netdev configured in 'host-launch-module'. qemu-vm.nix disables
    # predictable interface names, so the virtio NIC shows up as 'eth0';
    # the address is configured statically following the scheme shared
    # with the 'systemd-nspawn' mode (see 'sandbox/setup-nspawn.nix').
    # The bridge ('.254') is the default gateway and the launch script
    # masquerades the subnet so the VM has internet access.
    networking.useDHCP = false;
    networking.useHostResolvConf = false;
    services.resolved.enable = true;

    # Open the VM's firewall for the ports forwarded from the host
    # (see 'port-forwarding' in sandbox/config.nix). The launch script
    # DNATs inbound connections to the VM's address, but the DNATed
    # traffic still traverses the VM's own NixOS firewall (the
    # 'nixos-fw' INPUT chain), which drops it unless the 'guest-port'
    # is explicitly allowed. Mirror the 'guest-port' of each forwarding
    # entry into 'allowedTCPPorts'/'allowedUDPPorts' so the forwarded
    # traffic reaches the listening service without forcing the user to
    # disable the VM's firewall. Mirrors the same configuration in
    # 'sandbox/setup-nspawn.nix'.
    networking.firewall.allowedTCPPorts =
      lib.map (rule: rule.guest-port)
        (lib.filter (rule: rule.protocol == "tcp") sandbox-config.port-forwarding);
    networking.firewall.allowedUDPPorts =
      lib.map (rule: rule.guest-port)
        (lib.filter (rule: rule.protocol == "udp") sandbox-config.port-forwarding);

    systemd.network = {
      enable = true;
      networks."10-eth0" = {
        enable = true;
        matchConfig.Name = "eth0";
        dns = dns-servers;
        addresses = [
          { Address = "${vm-ip}/24"; }
        ];
        routes = [
          { Gateway = bridge-ip; }
        ];
      };
    };

    # Grant the VM's 'nixos' user 'CAP_NET_RAW' through a NixOS
    # security wrapper so that 'ping' (which uses SOCK_RAW sockets)
    # works for non-root users, mirroring the 'systemd-nspawn' path
    # (see 'sandbox/setup-nspawn.nix'). Unlike nspawn, the VM runs as
    # real root so the wrapper's 'setcap' during activation works
    # without any extra capability grant.
    security.wrappers.ping = {
      owner = "root";
      group = "root";
      capabilities = "cap_net_raw+ep";
      source = "${pkgs.iputils.out}/bin/ping";
    };

    # Drop the user into the workspace on login. 'loginShellInit' is
    # sourced from '/etc/profile' by login shells (the serial console
    # autologin spawns a login shell), so the user lands in the shared
    # workspace rather than in the ephemeral home. The rule is scoped
    # to the sandbox user so root (or any other account) is
    # unaffected. The 'cd' is best-effort: if the workspace is not
    # mounted (e.g. a manual login outside of the launch path) the
    # shell stays in the home directory.
    programs.bash.loginShellInit = ''
      if [ "$(id -un)" = "${user-name}" ]; then
        cd "${workspace-root}" 2>/dev/null || true
      fi
    '';
  };

  # Host-launch specifics that only apply to the real (non-test) VM:
  # the target platform, the tikal-prelude overlay on the VM's own
  # nixpkgs instance (so 'pkgs.tikal' is available to every NixOS
  # module imported into the sandbox), the headless serial console,
  # the resource sizing and the virtiofs workspace share. The NixOS
  # test framework provides its own VM wrapping for test nodes, so
  # these are not part of 'guest-module'.
  host-launch-module = {
    nixpkgs.hostPlatform = host-system;

    # Apply the tikal-prelude overlay to the VM's own nixpkgs
    # instance so that 'pkgs.tikal' is available to every NixOS
    # module imported into the sandbox (through 'nixos-modules'),
    # mirroring the overlay applied at the flake level (see
    # flakeModule.nix). Without this, any module referencing
    # 'pkgs.tikal' would fail to evaluate inside the real VM.
    nixpkgs.overlays = [ tikal-overlay ];

    imports = [
      "${nixpkgs}/nixos/modules/virtualisation/qemu-vm.nix"
    ];

    # Run the VM without a graphical display; the guest's serial
    # port (ttyS0) is connected directly to the terminal that
    # launched the VM, and the kernel console is placed on that
    # serial line (qemu-vm.nix sets 'console=ttyS0' when graphics is
    # disabled).
    virtualisation.graphics = false;

    # QEMU-specific resource sizing and persistent state, configured
    # under 'sandbox.qemu' in sandbox/config.nix. The memory and CPU
    # sizing are exposed there; the disk image is pinned under the
    # stable configuration path ('container-config') rather than the
    # default qemu-vm.nix location (a path relative to the launcher's
    # current directory) so the VM volume lives alongside the rest of
    # the instance's persistent state and survives re-launches from a
    # different directory.
    virtualisation.memorySize = sandbox-config.qemu.memory-size;
    virtualisation.cores = sandbox-config.qemu.cores;
    virtualisation.diskImage = "${container-config}/${sandbox-name}.qcow2";
    virtualisation.diskSize = sandbox-config.qemu.disk-size;

    # Attach the VM to the 'br<vlan>' bridge through the tap interface
    # created by the launch script (see 'sandbox/launch-qemu.sh'),
    # replacing qemu-vm.nix's default SLiRP userspace networking. The
    # tap is created and attached to the bridge before the VM boots;
    # 'script=no,downscript=no' tells qemu not to run any setup/teardown
    # scripts of its own (the launch script owns the lifecycle). The VM
    # configures the interface statically in 'guest-module' above. This
    # is forced to override qemu-vm.nix's default SLiRP netdev.
    virtualisation.qemu.networkingOptions = lib.mkForce [
      "-net nic,netdev=net0,model=virtio"
      "-netdev tap,id=net0,ifname=${tap-iface},script=no,downscript=no"
    ];

    # Share the bindfs-mounted staging directory (see
    # 'container-workspace-dir' and sandbox/launch-qemu.sh) as the
    # workspace through virtiofs (the share mechanism used by
    # qemu-vm.nix on Linux hosts). The launch script runs the VM as
    # root so that virtiofsd can honor the VM user's uid against the
    # bindfs-mounted tree; the default virtiofsd uid translation maps
    # the guest user's uid to the same host uid, so combined with the
    # bindfs '--map' the workspace appears owned by the VM's user
    # inside the VM while writes are stored on the host as the
    # launching user. qemu-vm.nix emits the source into the
    # run-nixos-vm script, so a literal path works here (the path is
    # the stable 'container-workspace-dir', not a shell variable).
    # The 'fileSystems' entry for the share is generated automatically
    # by qemu-vm.nix from 'sharedDirectories'.
    virtualisation.sharedDirectories.${workspace-tag} = {
      source = container-workspace-dir;
      target = workspace-root;
      writable = true;
    };

    # Share the persistent home directory (see 'container-home-dir')
    # as '/home' through virtiofs so that the user's home survives
    # re-creating the VM. The launch script pre-creates
    # '/home/<user>' inside the share and chowns it to the VM user
    # (see sandbox/launch-qemu.sh) so that the account owns its home
    # and can read and write it. As with the workspace, the VM is run
    # as root so virtiofsd honors the VM user's uid against the host
    # directory.
    virtualisation.sharedDirectories.${home-tag} = {
      source = container-home-dir;
      target = home-root;
      writable = true;
    };
  };

  nixos = nixpkgs.lib.nixosSystem {
    modules = [
      guest-module
      host-launch-module
    ] ++ sandbox-config.nixos-modules;
  };

  # The launcher is a 'writeScript' (its store path is the executable
  # itself) so that 'app.program = "${launch-sandbox}"' is a valid
  # single-path placeholder, matching the pattern used by the
  # 'systemd-nspawn' sandbox and the 'llm-agent' apps. Runtime tools
  # are referenced by absolute store path inside the script instead
  # of through 'runtimeInputs' (which is a 'writeShellApplication'
  # feature).
  #
  # The script body is kept in a separate file ('launch-qemu.sh')
  # and instantiated with the 'template' function, following the same
  # pattern used by the nspawn launcher ('launch.sh'). Only the
  # placeholders listed below are substituted; the script must
  # therefore avoid shell '${var}' braces for any variable that is
  # not a template key (use '$var' instead).
  launch-sandbox = pkgs.writeScript "launch-${sandbox-name}" (template ./launch-qemu.sh {
    inherit
      sandbox-name
      container-home-dir
      container-workspace-dir
      source-config
      user-name
      bridge
      tap-iface
      ipv4-subnet
      bridge-ip
      nft-table
      nft-forward-ruleset
      ;
    # Template substitution requires strings; the VM user's uid/gid
    # are integers (see 'vm-user-uid'/'vm-user-gid' above) so they
    # are converted here.
    vm-user-uid = toString vm-user-uid;
    vm-user-gid = toString vm-user-gid;
    bash = pkgs.bash;
    docopts = pkgs.docopts;

    run-nixos-vm = "${lib.getExe nixos.config.system.build.vm}";
    # bindfs and fusermount are pulled from nixpkgs (rather than
    # looked up on the host PATH) so the launcher is self-contained
    # and does not depend on the host having fuse/bindfs installed.
    # 'fusermount3' matches the fuse3 backend used by bindfs.
    bindfs = "${pkgs.bindfs}/bin/bindfs";
    fusermount = lib.getExe' pkgs.fuse3 "fusermount3";
    mountpoint = lib.getExe' pkgs.util-linux "mountpoint";
    # Network setup tools, also pulled from nixpkgs so the launcher
    # is self-contained. 'ip' manages the bridge and tap, 'iptables'
    # installs the forwarding/masquerading rules (mirroring
    # 'sandbox/setup.sh' used by the nspawn path) and 'nft' loads the
    # port-forwarding DNAT ruleset. 'sysctl' enables ip forwarding.
    # 'iptables' is the default (nft-backend) iptables, matching what
    # 'iptables' on the PATH of a NixOS host resolves to.
    ip = lib.getExe' pkgs.iproute2 "ip";
    iptables = lib.getExe' pkgs.iptables "iptables";
    nft = lib.getExe' pkgs.nftables "nft";
    sysctl = lib.getExe' pkgs.procps "sysctl";
  });

  # Integration test: boot the sandbox VM and verify it reaches
  # 'multi-user.target', that the workspace share is writable by the
  # VM user and that it shuts down cleanly. The test node imports the
  # same 'guest-module' (and 'nixos-modules') as the real VM, so the
  # test exercises the actual guest configuration; only the virtiofs
  # share differs: the test shares a host directory directly (no
  # bindfs remap) and runs virtiofsd as the test user (not root), so
  # the host directory is made world-writable for the writability
  # check.
  #
  # The host-side directory shared with the VM as the workspace
  # during the integration test. Kept under /tmp so it is writable in
  # the build sandbox.
  workspace-host-dir = "/tmp/sandbox-${sandbox-name}-workspace";

  # The host-side directory shared with the VM as its persistent
  # '/home' during the integration test. Mirrors 'workspace-host-dir'
  # (kept under /tmp for the same reason) and exercises the same
  # path the real launch exposes ('home-root' = /home).
  home-host-dir = "/tmp/sandbox-${sandbox-name}-home";
in
{
  config.apps."devtools/${sandbox-name}" = mkIf sandbox-config.enable {
    type = "app";
    program = "${launch-sandbox}";
    meta.description = "Launch and manage the '${sandbox-name}' sandbox QEMU virtual machine.";
  };
}
