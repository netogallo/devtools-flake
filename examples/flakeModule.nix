{ config, lib, ... }:
let
  ibl-colors = [
    { name = "RainbowRed"; fg = "#E06C75"; }
    { name = "RainbowYellow"; fg ="#E5C07B"; }
    { name = "RainbowBlue"; fg = "#61AFEF"; }
  ];
in
  {
    # Enable neovim using the 'prelude' preset.
    # Use the name 'prelude-nvim' for this setup
    config.development-tools.presets.prelude.neovim.prelude-nvim.enable = true;

    # Customize the telescope exclusions of the
    # 'prelude-nvim' setup
    config.development-tools.neovim.prelude-nvim = {
      plugins.telescope.globals.file-ignore-patterns = ["flake.lock"];
    };

    config.development-tools.ferngeist-acp-gateway.prelude-ferngeist = {
      enable = true;
    };

    #config.development-tools.llm-netogallo.prelude-llm = {
    #  enable = true;
    #  task-branch-prefix = "feature";
    #};

    # Configure a python environment
    config.development-tools.python.prelude-python = {
      enable = true;
      packages = py: with py; [ py.ipython ];
    };

    # A sandbox container running the 'opencode' configuration. The
    # sandbox owns the container host setup (networking, user, bind
    # mounts); the opencode 'nixos-module' installs opencode and git
    # inside it. The resulting app is 'devtools/opencode-sandbox'.
    # config.development-tools.sandbox.opencode-sandbox = {
    #   enable = true;
    #   nixos-modules = [
    #     config.development-tools.opencode.opencode.nixos-module
    #     # The python 'nixos-module' is not imported here yet: although
    #     # the tikal-prelude overlay is now applied to the sandbox's
    #     # container (see sandbox/setup-nspawn.nix) so 'pkgs.tikal' is available
    #     # to every imported module, the python 'application' is built
    #     # with 'pkgs.writeScript' and is therefore a single file, which
    #     # 'environment.systemPackages' (buildEnv) cannot merge into the
    #     # container's system path. That is a pre-existing packaging
    #     # issue in the python module, independent of the sandbox.
    #     #config.development-tools.python.prelude-python.nixos-module
    #   ];
    # };

    # config.development-tools.sandbox.opencode-sandbox-new = {
    #   enable = true;
    #   nixos-modules = [
    #     config.development-tools.opencode.opencode.nixos-module
    #     # The python 'nixos-module' is not imported here yet: although
    #     # the tikal-prelude overlay is now applied to the sandbox's
    #     # container (see sandbox/setup-nspawn.nix) so 'pkgs.tikal' is available
    #     # to every imported module, the python 'application' is built
    #     # with 'pkgs.writeScript' and is therefore a single file, which
    #     # 'environment.systemPackages' (buildEnv) cannot merge into the
    #     # container's system path. That is a pre-existing packaging
    #     # issue in the python module, independent of the sandbox.
    #     #config.development-tools.python.prelude-python.nixos-module
    #   ];
    # };

    config.development-tools.opencode.opencode = {
      enable = true;
    };

    # A sandbox running the 'opencode' configuration inside a QEMU
    # virtual machine instead of a systemd-nspawn container (see
    # 'virtualisation-mode'). The resulting app is
    # 'devtools/opencode-sandbox-qemu'.
    config.development-tools.sandbox.opencode-sandbox-qemu = {
      enable = true;
      virtualisation-mode = "qemu";
      # Forward host port 8080 to the VM's port 80 (see 'port-forwarding'
      # in sandbox/config.nix). Implemented through nft DNAT rules in
      # 'sandbox/launch-qemu.sh'.
      port-forwarding = [
        { host-port = 5788; guest-port = 5788; protocol = "tcp"; }
        { host-port = 5789; guest-port = 5789; protocol = "tcp"; }
      ];
      nixos-modules = [
        config.development-tools.opencode.opencode.nixos-module
        ({ pkgs, ... }: {
          config = {
            environment.systemPackages = with pkgs; [ tmux wget ];
          };
        })
      ];
    };

    # A sandbox running the 'opencode' configuration inside a
    # systemd-nspawn container instead of a QEMU virtual machine (see
    # 'virtualisation-mode'). The resulting app is
    # 'devtools/opencode-sandbox-nspawn'.
    config.development-tools.sandbox.opencode-sandbox-nspawn = {
      enable = true;
      node-number = 3;
      virtualisation-mode = "systemd-nspawn";
      port-forwarding = [
        { host-port = 5788; guest-port = 5788; protocol = "tcp"; }
      ];
      nixos-modules = [
        config.development-tools.opencode.opencode.nixos-module
        config.development-tools.ferngeist-acp-gateway.prelude-ferngeist.nixos-module
        ({ pkgs, ... }: {
          config = {
            environment.systemPackages = with pkgs; [ tmux wget ];
          };
        })
      ];
    };

    # A sandbox running the 'opencode' configuration inside a
    # systemd-nspawn container instead of a QEMU virtual machine (see
    # 'virtualisation-mode'). The resulting app is
    # 'devtools/opencode-sandbox-nspawn'.
    config.development-tools.sandbox.test-nspawn = {
      enable = true;
      node-number = 66;
      virtualisation-mode = "systemd-nspawn";
      port-forwarding = [

        # Todo: this is still not resolved. The traffic is not
        # forwarded from the host to this guest VM. See this example
        # running from the host:
        # [nix-shell:~/Projects/devtools-flake]$ wget 127.0.0.1:8000
        # Prepended http:// to '127.0.0.1:8000'
        # --2026-12-08 16:09:12--  http://127.0.0.1:8000/
        # Connecting to 127.0.0.1:8000... failed: Connection refused.
        # 
        # [nix-shell:~/Projects/devtools-flake]$ wget 192.168.42.66:8000
        # Prepended http:// to '192.168.42.66:8000'
        # --2026-12-08 16:09:25--  http://192.168.42.66:8000/
        # Connecting to 192.168.42.66:8000... connected.
        # HTTP request sent, awaiting response... 200 OK
        # Length: 6 [text/html]
        # Saving to: ‘index.html’
        # 
        # index.html                              100%[============================================================================>]       6  --.-KB/s    in 0s      
        # 
        # 2026-12-08 16:09:25 (1.12 MB/s) - ‘index.html’ saved [6/6]
        # 
        # It seems that the "--port" flag passed to nspawn in setup-nspawn.nix
        # is either not adding the necessary firewall rules or is not being
        # passed correctly to nspawn. Investigate and resolve this issue.
        # As reference, the firewall rules in the host look like this while
        # the container is running:
        #
        # [netogallo@nixos:~/Projects/devtools-flake]$ sudo iptables -L -v -n --line-numbers
        # [sudo] password for netogallo: 
        # Chain INPUT (policy ACCEPT 0 packets, 0 bytes)
        # num   pkts bytes target     prot opt in     out     source               destination         
        # 1    1361K 2074M nixos-fw   all  --  *      *       0.0.0.0/0            0.0.0.0/0           
        # 
        # Chain FORWARD (policy ACCEPT 0 packets, 0 bytes)
        # num   pkts bytes target     prot opt in     out     source               destination         
        # 1       28 11708 ACCEPT     all  --  *      br42    0.0.0.0/0            0.0.0.0/0           
        # 2     5565 5910K ACCEPT     all  --  *      br42    0.0.0.0/0            0.0.0.0/0            ctstate RELATED,ESTABLISHED
        # 3     3494 6632K ACCEPT     all  --  br42   *       0.0.0.0/0            0.0.0.0/0           
        # 
        # Chain OUTPUT (policy ACCEPT 0 packets, 0 bytes)
        # num   pkts bytes target     prot opt in     out     source               destination         
        # 
        # Chain nixos-drop (0 references)
        # num   pkts bytes target     prot opt in     out     source               destination         
        # 1        0     0 DROP       all  --  *      *       0.0.0.0/0            0.0.0.0/0           
        # 
        # Chain nixos-fw (1 references)
        # num   pkts bytes target     prot opt in     out     source               destination         
        # 1     196K  601M nixos-fw-accept  all  --  lo     *       0.0.0.0/0            0.0.0.0/0           
        # 2    1164K 1473M nixos-fw-accept  all  --  *      *       0.0.0.0/0            0.0.0.0/0            ctstate RELATED,ESTABLISHED
        # 3        0     0 nixos-fw-accept  tcp  --  *      *       0.0.0.0/0            0.0.0.0/0            tcp dpt:53
        # 4        0     0 nixos-fw-accept  icmp --  *      *       0.0.0.0/0            0.0.0.0/0            icmptype 8
        # 5        0     0 nixos-fw-accept  tcp  --  *      *       10.42.0.0/24         0.0.0.0/0            tcp dpt:22
        # 6        0     0 nixos-fw-accept  tcp  --  *      *       10.42.0.0/24         0.0.0.0/0            tcp dpt:5353
        # 7     1579  101K nixos-fw-log-refuse  all  --  *      *       0.0.0.0/0            0.0.0.0/0           
        # 
        # Chain nixos-fw-accept (6 references)
        # num   pkts bytes target     prot opt in     out     source               destination         
        # 1    1360K 2074M ACCEPT     all  --  *      *       0.0.0.0/0            0.0.0.0/0           
        # 
        # Chain nixos-fw-log-refuse (1 references)
        # num   pkts bytes target     prot opt in     out     source               destination         
        # 1      676 26046 nixos-fw-refuse  all  --  *      *       0.0.0.0/0            0.0.0.0/0            PKTTYPE != unicast
        # 2      903 75222 nixos-fw-refuse  all  --  *      *       0.0.0.0/0            0.0.0.0/0           
        # 
        # Chain nixos-fw-refuse (2 references)
        # num   pkts bytes target     prot opt in     out     source               destination         
        # 1     1579  101K DROP       all  --  *      *       0.0.0.0/0            0.0.0.0/0           
        { host-port = 8000; guest-port = 8000; protocol = "tcp"; }
      ];
      nixos-modules = [
        config.development-tools.opencode.opencode.nixos-module
        config.development-tools.ferngeist-acp-gateway.prelude-ferngeist.nixos-module
        ({ pkgs, ... }: {
          config = {
            environment.systemPackages = with pkgs; [ tmux wget ];
          };
        })
      ];
    };

    config.development-tools.sandbox.test-qemu = {
      enable = true;
      virtualisation-mode = "qemu";
      # Forward host port 8080 to the VM's port 80 (see 'port-forwarding'
      # in sandbox/config.nix). Implemented through nft DNAT rules in
      # 'sandbox/launch-qemu.sh'.
      port-forwarding = [
        { host-port = 30888; guest-port = 80; protocol = "tcp"; }
      ];

      node-number = 99;

      qemu = {
        memory-size = 1024;
        disk-size = 1024;
      };

      nixos-modules = [
        ({ pkgs, ... }: {
          config = {
            environment.systemPackages = with pkgs; [ tmux wget ];
          };
        })
      ];
    };

    config.development-tools.neovim.neovim-example1 = {
      enable = true;
      plugins.telescope = {
        enable = true;
        globals.file-ignore-patterns = ["flake.lock"];
      };
      plugins.indent-blankline = {
        enable = true;
        colors = ibl-colors;
      };
      keymaps = with config.development-tools.neovim.neovim-example1.commands.telescope; [
        {
          mode = "n";
          keymap = "<leader>ff";
          action = find-files;
          description = "Find files with telescope";
        }
        {
          mode = "n";
          keymap = "<leader>fg";
          action = live-grep;
          description = "Live grep search using telescope";
        }
      ];
    };

    config.development-tools.lite-llm.prelude-lite-llm = {
      enable = true;
      users = {
        alice = {};
      };
      models = {
        "master" = {
          model = "openrouter/mistralai/devstral-2512";
        };
      };
    };
  }
