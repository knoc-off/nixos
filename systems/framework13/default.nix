{
  lib,
  inputs,
  pkgs,
  self,
  config,
  hostname,
  ...
}:
let
  user = "knoff";
in
{
  imports = [
    # inputs.nixgl.packages.x86_64-linux.nixGLIntel

    self.nixosModules.tailnet
    {
      # Laptop client: enroll declaratively and keep MagicDNS on.
      services.tailnet = {
        enable = true;
        acceptDns = true;
      };
    }

    self.nixosModules.nix-cache
    {
      services.nixCache.leaf.enable = true;
    }

    self.nixosModules.users.knoff
    self.nixosModules.nix
    self.nixosModules.nh
    self.nixosModules.pipewire

    self.nixosModules.misc
    self.nixosModules.console

    self.nixosModules.btrfs-luks
    {
      disks.btrfsLuks = {
        enable = true;
        device = "/dev/nvme0n1";
        # Kept as "vdb" rather than the module default: renaming the disko
        # attribute would rewrite the generated device aliases on an
        # already-installed machine for no benefit.
        diskName = "vdb";
        swapSize = "32G";
      };
    }

    ./hardware-configuration.nix
    self.nixosModules.bluetooth
    self.nixosModules.fingerprint

    self.nixosModules.hyprland
    self.nixosModules.noctalia

    inputs.hardware.nixosModules.framework-13-7040-amd
    {
      hardware.uinput.enable = true;
    }

    {
      # services.ivpn.enable = true;
      services.mullvad-vpn.enable = true;

      # Keep the tailnet usable while Mullvad is connected. Mullvad's policy
      # routing sits ahead of tailscale's (ip rule 5209 vs 5270) and its
      # firewall drops whatever is not in its tunnel, so 100.64.0.0/10 and
      # MagicDNS (100.100.100.100) are black-holed. These are Mullvad's own
      # split-tunnel marks: the conntrack mark passes its firewall, the packet
      # mark skips its routing table.
      # https://mullvad.net/help/split-tunneling-with-linux-advanced
      #
      # A oneshot rather than networking.nftables.tables: that option moves
      # the whole firewall to the nftables backend.
      systemd.services.mullvad-tailnet = {
        description = "Exclude tailnet traffic from the Mullvad tunnel";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.nftables}/bin/nft -f ${pkgs.writeText "mullvad-tailnet.nft" ''
            table inet mullvad-tailnet
            delete table inet mullvad-tailnet
            table inet mullvad-tailnet {
              # Priority -50 is deliberate. After mangle (-150): tailscale's
              # CONNMARK --save-mark there would copy our packet mark into
              # the conntrack mark, which Mullvad then no longer recognises.
              # Before filter (0): Mullvad's chain there rejects port 53 and
              # everything off-tunnel unless the conntrack mark is already set.
              chain output {
                type route hook output priority -50; policy accept;
                ip daddr 100.64.0.0/10 ct mark set 0x00000f41 meta mark set 0x6d6f6c65
                ip6 daddr fd7a:115c:a1e0::/48 ct mark set 0x00000f41 meta mark set 0x6d6f6c65
              }
              # Connections that tailnet peers open to this machine.
              chain input {
                type filter hook input priority -100; policy accept;
                iifname "tailscale0" ct mark set 0x00000f41
              }
            }
          ''}";
          ExecStop = "${pkgs.nftables}/bin/nft delete table inet mullvad-tailnet";
        };
      };

      # Replies from the tailnet arrive on tailscale0, but with Mullvad up the
      # reverse route for their source is Mullvad's unless the packet carries
      # Mullvad's mark. Mullvad restores that mark on replies; tailscale's
      # CONNMARK --restore-mark (mangle/PREROUTING, masks 0xff0000) then
      # overwrites one byte of it, and the strict check drops the packet.
      networking.firewall.checkReversePath = "loose";

      # tailscaled finds its control server and DERP relay by this name, and
      # niko.ink is routed to MagicDNS, whose upstream lookups (1.1.1.1:53)
      # Mullvad rejects as a DNS leak. Without the entry the node drops off
      # the tailnet as soon as Mullvad connects.
      networking.hosts.${self.lib.publicIp.oink} = [ "headscale.niko.ink" ];
    }

    self.nixosModules.lspmux
    { services.lspmux.enable = true; }

    self.nixosModules.boot

    self.nixosModules.sops
    {
      sops = {
        defaultSopsFile = ./secrets.yaml;
        secrets = {
          "shell_environment/RHIZOME_TOKEN" = {
            owner = "knoff";
            sopsFile = self.lib.sharedSecrets;
          };
          # cjo's fireworks-ai provider (forwarded into the jail).
          "shell_environment/FIREWORKS_API_KEY".owner = "knoff";
          "firefox/kagi-token" = {
            owner = "knoff";
            sopsFile = self.lib.sharedSecrets;
          };
        };
      };
    }

    {
      services.greetd =
        let
          tuigreet = "${pkgs.tuigreet}/bin/tuigreet";
        in
        {
          enable = true;
          settings = {
            default_session = {
              command = "${tuigreet} --time --remember --cmd 'uwsm start hyprland-uwsm.desktop'";
              user = "greeter";
            };
          };
        };
    }

    self.nixosModules.fish

    #./modules/yubikey.nix
  ];

  environment.systemPackages = with pkgs; [
    moreutils
    self.packages.${stdenv.hostPlatform.system}.comfy-cli
  ];

  programs = {
    virt-manager.enable = true; # GUI frontend for libvirtd VMs below
    direnv = {
      enable = true;
      silent = true;
    };
  };

  virtualisation = {
    libvirtd = {
      enable = true;

      qemu.swtpm.enable = true;
    };
  };

  programs = {
    nix-ld = {
      enable = true;
      libraries = with pkgs; [
        libxcursor
        libxrandr
        libx11
        libGL
        stdenv.cc.cc
        SDL2
        SDL2_image
        libz
      ];
    };
    dconf.enable = true;
  };

  programs.steam.enable = true;
  services = {
    gvfs.enable = true;
    devmon.enable = true;
    udisks2.enable = true;
    upower = {
      enable = true;
      # upower needs low > critical > action, so critical moves up with action.
      percentageCritical = 15;
      percentageAction = 10;
      # Resume needs no resume=/resume_offset= here: systemd writes the
      # swapfile location to the HibernateLocation EFI variable and the
      # systemd initrd reads it back.
      criticalPowerAction = "Hibernate";
    };
    accounts-daemon.enable = true;

    logind.settings.Login = {
      HandleLidSwitch = "suspend";
      HandlePowerKey = "suspend";
    };

    flatpak.enable = true;

    resolved.enable = true;

    fwupd.enable = true;

    openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = lib.mkDefault "no";
      };
    };

    xserver.xkb.layout = "us";

    printing = {
      enable = true;
      drivers = with pkgs; [
        hplip
        gutenprint
        foo2zjs
      ];
    };

    avahi = {
      enable = true;
      nssmdns4 = true;
    };

    libinput.enable = true;

    # brightnessctl ships its own udev rule granting the `video` group write
    # access to backlight sysfs nodes; without it, brightness keybinds silently
    # fail to change /sys/class/backlight/*/brightness.
    udev.packages = [ pkgs.brightnessctl ];

    udev.extraRules = ''
      SUBSYSTEM=="usb", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="8010", MODE="0666"
      SUBSYSTEM=="usb", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="8012", MODE="0666"
      SUBSYSTEM=="usb", ATTRS{idVendor}=="0483", ATTRS{idProduct}=="3748", MODE="0666"
      SUBSYSTEM=="usb", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="7523", MODE="0666"
      SUBSYSTEM=="usb", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="5523", MODE="0666"

      KERNEL=="uinput", MODE="0660", GROUP="uinput", OPTIONS+="static_node=uinput"
    '';
  };

  programs.localsend.enable = true;

  # The browser-exec userscript library, for Violentmonkey on the phone: open
  # http://framework13.tail.niko.ink:8787/ and tap a script to install it;
  # Violentmonkey then polls that URL for updates. Tailnet-only through the
  # firewall rule below.
  services.static-web-server = {
    enable = true;
    root = "/home/${user}/.local/share/browser-exec/userscripts";
    configuration.general = {
      directory-listing = true;
      # The default sends max-age=1y for .js, which would hide every update.
      cache-control-headers = false;
    };
  };

  networking = {
    firewall = {
      enable = true;
      allowedTCPPorts = [
        22000
        38071
        21027
        53317
      ];
      allowedUDPPorts = [
        22000
        21027
        38071
        53317
      ];
      interfaces.tailscale0.allowedTCPPorts = [
        8080
        8787 # static-web-server (userscripts)
      ];
      interfaces.wlp1s0.allowedTCPPorts = [ 8080 ];
      #extraCommands = ''
      #  iptables -A INPUT -p tcp --dport 22000 -s niko.ink -j ACCEPT
      #  iptables -A INPUT -p udp --dport 21027 -s niko.ink -j ACCEPT
      #'';
    };
  };

  console = {
    packages = with pkgs; [ terminus_font ];
    font = "${pkgs.terminus_font}/share/consolefonts/ter-i22b.psf.gz";
    useXkbConfig = true;
  };

  fonts = {
    enableDefaultPackages = true;
    packages = with pkgs; [
      noto-fonts
      noto-fonts-cjk-sans
      noto-fonts-color-emoji
      liberation_ttf
      fira-code
      fira-code-symbols
      mplus-outline-fonts.githubRelease
      dina-font
      proggyfonts
      pkgs.nerd-fonts.fira-code
    ];
    fontconfig.defaultFonts = {
      monospace = [ "FiraCode Nerd Font Mono" ];
    };
  };

  boot.custom = {
    enable = true;
    type = "lanzaboote";
    efiSupport = true;
    # The pre-module ./boot.nix left systemd-boot's editor enabled; keep it
    # rather than silently taking the module's hardened default.
    editor = true;
  };

  boot = {
    binfmt.emulatedSystems = [ "aarch64-linux" ];
    kernelParams = [ "usbcore.autosuspend=-1" ];
    kernel.sysctl = {
      # zram is RAM-speed, so be eager to use it before reclaiming caches.
      # The disk swapfile stays as a low-priority overflow only.
      "vm.swappiness" = 150;
      # Increase inotify limits for rust-analyzer and other file watchers
      "fs.inotify.max_user_watches" = 524288;
      "fs.inotify.max_user_instances" = 1024;
    };
  };

  # Make the hibernation image as small as possible. With the kernel default
  # (2/5 of RAM) a loaded session missed the half-of-RAM limit and failed
  # with "PM: hibernation: Not enough free memory".
  systemd.tmpfiles.rules = [ "w /sys/power/image_size - - - - 0" ];

  # Compressed in-RAM swap. zstd compresses typical app memory ~3:1 at
  # RAM speed, which absorbs pressure spikes without thrashing the slow
  # btrfs disk swapfile (kept as a lower-priority overflow).
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
    priority = 100;
  };

  users = {
    users.${user} = {
      shell = pkgs.fish;
      isNormalUser = lib.mkDefault true;
      extraGroups = [
        "wheel"
        "audio"
        "video"
        "dialout"
        "uinput"
        "input"
        "lp"
      ]
      ++ lib.optional config.virtualisation.libvirtd.enable "libvirtd"
      ++ lib.optional config.networking.networkmanager.enable "networkmanager";
      initialPassword = "password";
      openssh.authorizedKeys.keys = [ ];
    };
  };

  system.stateVersion = "23.11";
}
