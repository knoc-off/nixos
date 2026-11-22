{
  inputs,
  self,
}:
{
  nixos =
    {
      pkgs,
      upkgs,
      ...
    }:
    let
      user = "niko";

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
        inputs.home-manager.nixosModules.home-manager
        self.nixosModules.jegrep
      ];

      home-manager = {
        backupFileExtension = "bak";
        useGlobalPkgs = true;
        useUserPackages = true;
        extraSpecialArgs = { inherit self inputs upkgs; };

        users.${user} =
          {
            pkgs,
            lib,
            config,
            ...
          }:
          {
            imports = [
              self.homeModules.cli-tools
              self.homeModules.ghostty
              self.homeModules.pueue

              self.homeModules.shell
              self.homeModules.scripts
              self.homeModules.fish

              self.homeModules.mpv

              self.homeModules.yazi

              self.homeModules.editor

              self.homeModules.firefox-neo

              self.homeModules.environment

              self.homeModules.lspmux

              self.homeModules.cj
              {
                programs.cj = {
                  enable = true;
                  datadog = true;
                };
              }

              self.homeModules.hyprland
              self.homeModules.noctalia
              self.homeModules.stylix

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
                    # Wired headphones
                    "alsa_output.pci-0000_c1_00.6.analog-stereo:Headphones" = {
                      preset = "passthrough";
                      description = "Ryzen HD Audio Controller Analog Stereo";
                    };
                    # AirPods Pro 2 (A2DP)
                    "bluez_output.F0_04_E1_D9_23_73.1:Headphone" = {
                      preset = "passthrough";
                      description = "AirPods Pro";
                    };
                    # AirPods Pro 2 (HFP/handsfree)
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

              self.homeModules.git
              {
                programs.git = {
                  enable = true;
                  settings.user = {
                    name = "${user}";
                    email = "selby@niko.ink";
                  };
                };
              }
              self.homeModules.starship
              { programs.starshipLinear.enable = true; }

              self.homeModules.kanata
              self.homeModules.keylayers
              self.homeModules.slack
              {
                keyLayers = {
                  enable = true;
                  layers.base.capsbinds = {
                    ctrl = presets.baseCtrlKeys;
                    keys = presets.navKeys;
                  };
                  # QEMU Windows VM: a held Super makes Windows pop Start, so
                  # caps carries no Super here. Only the listed keys reach
                  # Hyprland, as quick Super+key chords (workspaces, overview,
                  # dropdown) -- enough to get back out of the VM.
                  layers.windows-vm = {
                    classes = [ "qemu" ];
                    capsSuper = false;
                    capsbinds = {
                      ctrl = presets.baseCtrlKeys;
                      super = [
                        "tab"
                        "grv"
                      ]
                      ++ map toString (lib.range 1 9);
                      keys = presets.navKeys;
                    };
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
                    extraDefCfg = "danger-enable-cmd yes process-unmapped-keys yes override-release-on-activation yes";
                  };
                };
              }

              self.homeModules.xdg

              {
                programs.fish.functions.win-to-desktop = ''
                  windows-vm-scp $argv[1] vmadmin@127.0.0.1:'C:/Users/vmadmin.TEMPLATE--KHGDG/Desktop/'
                '';
              }
            ];

            home = {
              username = user;
              homeDirectory = "/home/${user}";
            };

            # linear
            home.sessionVariables = {
              LINEAR_TEAM_ID = "int";
              LINEAR_ISSUE_SORT = "priority";

              # Build Rust artifacts in RAM (tmpfs at /cargo-ram, defined in the
              # thinkpad-work system config) to keep the build write storm off the
              # encrypted btrfs NVMe. rust-analyzer is unaffected: it has its own
              # on-disk targetDir and CARGO_TARGET_DIR isn't in lspmux pass_environment.
              # CARGO_TARGET_DIR = "/cargo-ram/target";
            };

            services = {
              playerctld.enable = true;

              batsignal.enable = true;
            };

            programs = {
              nix-index = {
                enable = true;
              };
              home-manager.enable = true;
            };

            home.packages = with pkgs; [
              (qemu.overrideAttrs (old: {
                configureFlags = old.configureFlags ++ [ "--enable-gtk-clipboard" ];
              }))

              upkgs.gh

              upkgs.foliate
              upkgs.readest

              self.packages.${pkgs.stdenv.hostPlatform.system}.neovim

              spotify

              gnome-calculator
              dragon-drop

              usbutils
              watchexec
              quicksand

              libratbag
              piper

              sops # should maybe source this package somewhere common.
            ];

            home.stateVersion = "23.05";

            fonts.fontconfig.enable = true;

            systemd.user.startServices = "sd-switch";
          };
      };

      # One password try: a wrong password in host-query's askpass dialog
      # fails immediately instead of re-prompting (and blocking the server).
      security.sudo.extraConfig = ''
        Defaults:${user} passwd_tries=1
      '';
    };
}
