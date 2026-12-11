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
      host-firewall-management = {
        # Whether the sandbox's launch script automatically adds the
        # necessary firewall rules to ferry traffic to/from the sandbox
        # and the internet. When enabled (the default) the launch
        # script delegates the bridge and firewall setup/teardown to
        # the sandbox's setup script (see sandbox/setup.sh).
        enable = true;
      };
      nixos-modules = [
        config.development-tools.opencode.opencode.nixos-module

        # This adds the ferngeist-acp-gateway.prelude-ferngeist nixos configuration option
        config.development-tools.ferngeist-acp-gateway.prelude-ferngeist.nixos-module
        ({ pkgs, ... }: {
          config = {
            environment.systemPackages = with pkgs; [ tmux wget ];

            # Configure the ferngeist daemon. This enables the
            # '<name>-ferngeist-gateway' systemd service (running
            # 'ferngeist-gateway daemon run --lan') inside the
            # container and opens firewall port 5788, exposed here
            # through the sandbox's 'port-forwarding'.
            devtools-flake.ferngeist-acp-gateway.prelude-ferngeist = {
              daemon = {
                enable = true;
              };
            };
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
