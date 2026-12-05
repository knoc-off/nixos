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

  windowsVmHelpers =
    let
      vmPort = "2223";
      vmPass = "admin";
      vmUser = "vmadmin";
    in
    pkgs.symlinkJoin {
      name = "windows-vm-helpers";
      paths = [
        (pkgs.writeShellScriptBin "windows-vm-ssh" ''
          exec ${pkgs.sshpass}/bin/sshpass -p ${vmPass} \
            ${pkgs.openssh}/bin/ssh -p ${vmPort} \
            -o StrictHostKeyChecking=no -o WarnWeakCrypto=no -4 \
            ${vmUser}@127.0.0.1 "$@"
        '')
        (pkgs.writeShellScriptBin "windows-vm-scp" ''
          exec ${pkgs.sshpass}/bin/sshpass -p ${vmPass} \
            ${pkgs.openssh}/bin/scp -P ${vmPort} \
            -o StrictHostKeyChecking=no -o WarnWeakCrypto=no -4 \
            "$@"
        '')
      ];
    };

  # should maybe change how this works here
  user = "niko";
in
{
  imports = [
    self.nixosModules.tailnet
    {
      services.tailnet = {
        enable = true;
        acceptDns = true;
      };
    }

    self.nixosModules.nix-cache
    {
      services.nixCache.leaf.enable = true;
    }

    self.nixosModules.users.niko
    self.nixosModules.nix
    self.nixosModules.nh
    self.nixosModules.pipewire

    self.nixosModules.misc
    self.nixosModules.console

    self.nixosModules.btrfs-luks

    ./hardware-configuration.nix
    self.nixosModules.bluetooth
    self.nixosModules.fingerprint

    self.nixosModules.hyprland
    self.nixosModules.noctalia

    inputs.hardware.nixosModules.lenovo-thinkpad
    inputs.hardware.nixosModules.common-cpu-intel
    inputs.hardware.nixosModules.common-gpu-intel
    inputs.hardware.nixosModules.common-pc-laptop
    inputs.hardware.nixosModules.common-pc-ssd

    {
      # Arrow Lake-P (PCI ID 7d51) GPU driver selection:
      # xe: i915_flip kworkers get stuck in D-state, causing system-wide I/O
      #     stalls and intermittent multi-second freezes (kernel 6.19.3).
      # i915: has had GPU HANG reports on this hardware in earlier kernels.
      # Using i915 for now as the lesser of two evils -- revisit when xe
      # display flip handling matures.
      hardware.intelgpu.driver = "i915";
      boot.blacklistedKernelModules = [
        "ac" # battery issues with detection
      ];
      hardware.uinput.enable = true;
    }

    self.nixosModules.lspmux
    { services.lspmux.enable = true; }

    self.nixosModules.boot

    self.nixosModules.sops
    {
      # todo: setup a systemd service, that will initialize the sops stuff.
      # would need to generate a pub key and ideally write it to the file.
      sops = {
        defaultSopsFile = ./secrets.yaml;
        secrets = {
          "shell_environment/_ANTHROPIC_API_KEY".owner = "niko";
          "shell_environment/RHIZOME_TOKEN" = {
            owner = "niko";
            sopsFile = ../../modules/shared-secrets.yaml;
          };
          "shell_environment/FIGMA_CLIENTID".owner = "niko";
          "shell_environment/FIGMA_CLIENTSECRET".owner = "niko";
          "shell_environment/GOOGLE_TOTP_KEY".owner = "niko";
          # For the linear CLI (LINEAR_* in modules/users/niko.nix).
          "shell_environment/LINEAR_API_KEY".owner = "niko";
          # Work Jev key instead of the shared (private) one from modules/jegrep.nix.
          # Same /run/secrets path, so jegrep and the opencode jail pick it up.
          "jev/api-key" = {
            sopsFile = lib.mkForce ./secrets.yaml;
            key = "jev-token";
          };
        };
      };
    }

    # onepass
    {
      programs._1password.enable = true;
      programs._1password-gui = {
        enable = true;
        polkitPolicyOwners = [ "knoff" ];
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

  # Meet as a standalone app window; Chrome itself stays off PATH.
  home-manager.users.${user}.xdg.desktopEntries.google-meet = {
    name = "Google Meet";
    # Meet has no dark theme of its own, so let Chrome darken the page.
    # WaylandWindowDecorations is repeated because a second --enable-features replaces the wrapper's.
    exec = "${pkgs.google-chrome}/bin/google-chrome-stable --enable-features=WaylandWindowDecorations,WebContentsForceDark --app=https://meet.google.com";
    icon = "${./google-meet.png}";
  };

  # Chrome is only the Meet window: hand every other URL to the default browser.
  programs.chromium = {
    enable = true; # writes policy files only, installs nothing
    extraOpts = {
      BrowserSwitcherEnabled = true;
      # These two policies have no "BrowserSwitcher" prefix.
      # Chrome's wrapper exports an LD_LIBRARY_PATH with its own nss, which keeps Firefox from loading libxul.
      AlternativeBrowserPath = "${pkgs.coreutils}/bin/env";
      AlternativeBrowserParameters = [
        "--unset=LD_LIBRARY_PATH"
        "${pkgs.xdg-utils}/bin/xdg-open"
        "\${url}"
      ];
      # Add an SSO host here ("!sso.example.com") if re-login gets thrown to the default browser.
      BrowserSwitcherUrlList = [
        "*"
        "!meet.google.com"
        "!accounts.google.com"
      ];
      BrowserSwitcherDelay = 0;
      BrowserSwitcherKeepLastChromeTab = false;
    };
  };

  environment.systemPackages = with pkgs; [

    moreutils
    windowsVmHelpers

    awscli2
    podman-compose
    postgresql

    (writeShellApplication {
      name = "staging_aws_run";
      runtimeInputs = [ awscli2 ];
      text = ''
        if [ "$#" -eq 0 ]; then
          echo "usage: staging_aws_run <command> [args...]" >&2
          exit 2
        fi
        AWS_PROFILE="''${STAGING_AWS_PROFILE:-nelly-db-service-user}"
        export AWS_PROFILE
        aws sts get-caller-identity >/dev/null 2>&1 || aws sso login
        exec "$@"
      '';
    })
  ];

  services.power-profiles-daemon.enable = true;

  disks.btrfsLuks = {
    enable = true;
    device = "/dev/nvme0n1";
    # Small disk swap as an OOM fallback only; zram (below) is the primary swap.
    swapSize = "8G";
    hibernation = false;
  };

  # Compressed in-RAM swap. Primary swap path now that hibernation is disabled --
  # keeps swap traffic off the NVMe (which stalls waking from deep power states).
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
    priority = 100;
  };

  # Two independent OOM killers. The kernel's own never fires here -- swap
  # "exists", so the box thrashes zram/swapfile into a freeze instead.
  # Stock NixOS starts oomd but points it at nothing (`oomctl` shows no cgroups).
  systemd.oomd = {
    enable = true;
    enableRootSlice = true;
    # Not enableSystemSlice: oomd must not reap sshd/NetworkManager, which are
    # what keep the box recoverable remotely.
    enableUserSlices = true;
    settings.OOM = {
      # Default 90% of ~39G swap = acting long after the desktop stopped responding.
      SwapUsedLimit = "70%";
      DefaultMemoryPressureLimit = "50%";
      DefaultMemoryPressureDurationSec = "10s";
    };
  };

  # Backstop: dumb free-RAM poller, shares no mechanism with oomd (no PSI, no
  # cgroups). --prefer/--avoid match /proc/pid/comm, truncated to 15 chars.
  services.earlyoom = {
    enable = true;
    freeMemThreshold = 4;
    freeSwapThreshold = 20;
    enableNotifications = true;
    extraArgs = [
      "--prefer"
      "^(rustc|rust-analyzer|cargo|cc1|cc1plus|ld|clang)$"
      "--avoid"
      "^(Hyprland|ghostty|systemd|sshd|dbus-broker|nvim|greetd)$"
    ];
  };

  # Throwaway cargo build artifacts in RAM -- keeps the ~100 MB/s build write
  # storm off the encrypted btrfs NVMe. Volatile: lost on reboot (full rebuild).
  # fileSystems."/cargo-ram" = {
  #   fsType = "tmpfs";
  #   options = ["size=32G" "uid=1000" "gid=100" "mode=0755"];
  # };

  programs = {
    direnv = {
      enable = true;
      silent = true;
    };
  };

  security.sudo.extraRules = [
    {
      users = [ user ];
      commands = [
        {
          command = "${pkgs.wgnord}/bin/wgnord";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  programs = {
    nix-ld = {
      enable = true;
      libraries = with pkgs; [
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
    upower.enable = true;
    accounts-daemon.enable = true;

    logind.settings.Login = {
      HandleLidSwitch = "suspend";
      HandlePowerKey = "lock";
      HandlePowerKeyLongPress = "poweroff";
    };

    # flatpak.enable = true;

    resolved.enable = true;

    fwupd.enable = true;

    openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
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

    udev.extraRules = ''
      SUBSYSTEM=="usb", ATTRS{idVendor}=="0483", ATTRS{idProduct}=="3748", MODE="0666"
      SUBSYSTEM=="usb", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="7523", MODE="0666"
      SUBSYSTEM=="usb", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="5523", MODE="0666"

      KERNEL=="uinput", MODE="0660", GROUP="uinput", OPTIONS+="static_node=uinput"
    '';
  };

  programs.localsend.enable = true;
  networking.hosts = {
    "0.0.0.0" = [ "sfrclak.com" ];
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
        54321
        22000
        21027
        38071
        53317
      ];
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

  systemd.tmpfiles.rules = [ "d /var/secrets 0750 root root -" ];

  networking.wg-quick.interfaces.wg0 = {
    configFile = "/var/secrets/wg0-tunnel-work.conf";
  };

  boot.custom = {
    enable = true;
    # After first install: enroll secure boot keys with `sbctl`, then switch to "lanzaboote"
    # type = "lanzaboote";
    type = "systemd-boot";
    efiSupport = true;
  };

  boot = {
    # WORKAROUND: aes_generic was merged into the kernel proper in Linux 7.0
    # and no longer exists as a loadable module.  The nixpkgs default
    # boot.initrd.luks.cryptoModules still lists it, causing initrd builds to
    # fail.  Override with the same list minus aes_generic.
    # TODO: remove once nixpkgs drops aes_generic from cryptoModules default.
    initrd.luks.cryptoModules = [
      "aes"
      "blowfish"
      "twofish"
      "serpent"
      "cbc"
      "xts"
      "lrw"
      "sha1"
      "sha256"
      "sha512"
      "af_alg"
      "algif_skcipher"
      "cryptd"
      "input_leds"
    ];

    kernelPackages = pkgs.linuxPackages_latest;
    kernelParams = [
      "usbcore.autosuspend=-1"
      # SK Hynix HFS001TFM9X179N hangs for seconds waking from deep NVMe power
      # states (APST); disable them to stop intermittent whole-system freezes
      # (notably during bursty git I/O after the drive has gone idle).
      "nvme_core.default_ps_max_latency_us=0"
      # Let i915 claim the Arrow Lake-P GPU normally no force_probe
      "i915.enable_psr=0" # Disable Panel Self Refresh - mitigates atomic update failures and freezes on Arrow Lake-P
    ];
    kernel.sysctl = {
      # zram is fast RAM-backed swap, so prefer swapping to it readily rather
      # than holding cold anonymous pages in RAM. (Higher = use swap sooner.)
      "vm.swappiness" = 100;
      # Reclaim vfs caches less aggressively (default 100 = equal pressure on
      # page-cache vs dentries/inodes; 50 = keep more dentries/inodes cached)
      "vm.vfs_cache_pressure" = 50;
      # Increase inotify limits for rust-analyzer and other file watchers
      "fs.inotify.max_user_watches" = 524288;
      "fs.inotify.max_user_instances" = 1024;
      # Wake kswapd at ~2% free instead of the 0.1% default, so reclaim starts
      # while there is headroom left for the OOM killers to act in.
      "vm.watermark_scale_factor" = 200;
      # Was 16 (sync only). 1 enables Alt+PrtSc+F (kill largest process) and
      # Alt+PrtSc+R,E,I,S,U,B -- handled in the keyboard IRQ path, so they
      # still work when userspace is wedged.
      "kernel.sysrq" = 1;
    };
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
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID7HocV04erAJfAT9swZ/PBsrVkwySxkX5b6rGRaTXAh niko@mac"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJojYXf9Koo8FT/vWB+skUbrgWCkng158wJvHX0zJBXb selby@niko.ink"
      ];
    };
  };

  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID7HocV04erAJfAT9swZ/PBsrVkwySxkX5b6rGRaTXAh niko@mac"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJojYXf9Koo8FT/vWB+skUbrgWCkng158wJvHX0zJBXb selby@niko.ink"
  ];

  virtualisation = {
    containers.enable = true;
    podman = {
      enable = true;
      defaultNetwork.settings.dns_enabled = true;
    };
  };

  system.stateVersion = "23.11";
}
