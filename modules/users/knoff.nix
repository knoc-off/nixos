{
  inputs,
  self,
}:
{
  nixos =
    {
      pkgs,
      lib,
      config,
      ...
    }:
    let
      user = "knoff";
      upkgs = import inputs.nixpkgs-unstable {
        inherit (pkgs.stdenv.hostPlatform) system;
        config = {
          allowUnfree = true;
        };
      };

      inherit (self.lib.keyLayers) presets;

      type-date = pkgs.writeShellApplication {
        name = "type-date";
        runtimeInputs = with pkgs; [
          wtype
          wl-clipboard
          coreutils
        ];
        text = ''
          stamp=$(date +%Y-%m-%dT%H:%M:%S)
          wl-copy --trim-newline "$stamp"
          sleep 0.05
          wtype -M ctrl v -m ctrl
        '';
      };
    in
    {

      imports = [
        # Wiring, identity and the terminal profile; this file is the desktop half.
        self.nixosModules.users.knoff-base

        self.nixosModules.jegrep
      ];

      home-manager = {
        users.${user} =
          {
            pkgs,
            lib,
            config,
            ...
          }:
          let
            freecadMcp = inputs.private.packages.${pkgs.stdenv.hostPlatform.system}.freecad-robust-mcp;
          in
          {
            imports = [
              self.homeModules.ghostty
              {
                # Over ssh: install xterm-ghostty on hosts that lack it, fall
                # back to xterm-256color where that fails, and forward
                # COLORTERM and TERM_PROGRAM. Set here and not in ghostty.nix
                # so the work laptop does not start writing ~/.terminfo on
                # work servers.
                programs.ghostty.settings.shell-integration-features = "ssh-env,ssh-terminfo";
              }

              self.homeModules.mpv

              self.homeModules.firefox-neo
              self.homeModules.zen-browser

              self.homeModules.environment

              self.homeModules.hyprland
              self.homeModules.noctalia
              self.homeModules.stylix
              self.homeModules.quickshell-overview
              { programs.quickshell-overview.enable = true; }

              self.homeModules.easyeffects
              {
                services.easyeffects = {
                  enable = true;

                  autoload.output = {
                    # Built-in speakers get Framework 13 measured EQ correction
                    "alsa_output.pci-0000_c1_00.6.analog-stereo:Speakers" = {
                      preset = "framework-speakers";
                      description = "Ryzen HD Audio Controller Analog Stereo";
                    };
                    # Wired headphones -- no processing
                    "alsa_output.pci-0000_c1_00.6.analog-stereo:Headphones" = {
                      preset = "passthrough";
                      description = "Ryzen HD Audio Controller Analog Stereo";
                    };
                    # AirPods Pro 2 (A2DP) -- no processing
                    "bluez_output.F0_04_E1_D9_23_73.1:Headphone" = {
                      preset = "passthrough";
                      description = "AirPods Pro";
                    };
                    # AirPods Pro 2 (HFP/handsfree) -- no processing
                    "bluez_output.F0_04_E1_D9_23_73.1:Handsfree" = {
                      preset = "passthrough";
                      description = "AirPods Pro";
                    };
                  };

                  autoload.input = {
                    # Built-in mic gets noise suppression
                    "alsa_input.pci-0000_c1_00.6.analog-stereo:Internal Microphone" = {
                      preset = "mic-denoise";
                      description = "Ryzen HD Audio Controller Analog Stereo";
                    };
                  };
                };
              }

              {
                # Plain Anki, no addons -- marki writes directly into the
                # collection file via SQLite. Anki must be closed while
                # running `marki push`, since it holds an exclusive lock
                # on the collection for its entire runtime.
                home.packages = [ pkgs.anki ];
              }

              self.homeModules.kanata
              self.homeModules.keylayers
              {
                keyLayers = {
                  enable = true;
                  layers.base.capsbinds = {
                    ctrl = presets.baseCtrlKeys;
                    keys = presets.navKeys;
                  };
                };
              }

              {
                services.kanata = {
                  enable = true;
                  package = upkgs.kanata-with-cmd;

                  keyboards.main = {
                    devices = [ ]; # Auto-detect keyboards
                    excludeDevices = [
                      "Logitech USB Receiver"
                    ];
                    port = 52545;
                    extraDefCfg = "danger-enable-cmd yes process-unmapped-keys yes";
                  };
                };
              }

              self.homeModules.thunderbird

              self.homeModules.xdg

            ];

            services = {
              playerctld.enable = true;
              emailManager = {
                enable = true;
                profile = "${user}";
              };

              batsignal.enable = true;
            };

            home = {
              packages = with pkgs; [
                upkgs.orca-slicer
                upkgs.foliate
                upkgs.readest

                upkgs.trilium-desktop

                upkgs.notion-app-enhanced

                spotify

                # Must come from nixpkgs, not unstable: the session's Kvantum/qt6ct
                # style plugins are built against nixpkgs' qtbase. An unstable
                # prismlauncher links a newer qtbase, so qt6ct fails to resolve
                # kvantum as its base style and proxies itself instead, recursing
                # in QProxyStyle::standardPalette until the stack overflows.
                prismlauncher

                gnome-calculator
                dragon-drop

                openscad
                upkgs.freecad
                # For the one-time `freecad-mcp --pair-bridge`.
                freecadMcp

                quicksand

                libratbag
                piper
              ];
            };

            # FreeCAD MCP for cj. The workbench is the half that runs inside
            # FreeCAD; the directory name tracks FreeCAD's version (v1-1 = 1.1.x).
            xdg.dataFile."FreeCAD/v1-1/Mod/RobustMCPBridge".source = freecadMcp.workbench;

            # Always on: it sleeps until FreeCAD's bridge ("Start MCP Bridge")
            # listens, and only then opens its own port.
            systemd.user.services.freecad-mcp = {
              Unit.Description = "FreeCAD MCP server (HTTP, for cj)";
              Service = {
                ExecStart = "${freecadMcp}/bin/freecad-mcp-serve";
                Restart = "on-failure";
                RestartSec = 5;
              };
              Install.WantedBy = [ "default.target" ];
            };

            fonts.fontconfig.enable = true;
          };
      };
    };
}
