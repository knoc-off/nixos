{
  inputs,
  config,
  hostname,
  lib,
  pkgs,
  self,
  ...
}:
let
  user = "tv";
in
{
  imports = [
    self.nixosModules.kdeconnect
    ./services/minecraft.nix
    ./services/minecraft-snapshots.nix
    ./services/nix-autobuild.nix
    ./services/anki.nix
    inputs.private.nixosModules.compat-proxy
    { services.compat-proxy.oauthTokenSopsFile = self.lib.sharedSecrets; }
    ./services/ai.nix
    inputs.private.nixosModules.sieve
    ./services/sieve.nix
    ./services/usenet.nix
    ./services/power-log.nix
    ./services/security-cam.nix
    ./services/opencode.nix

    self.nixosModules.sops
    {
      sops = {
        defaultSopsFile = ./secrets.yaml;

        secrets = {
          "services/ntfy/publish-token".sopsFile = self.lib.sharedSecrets;
          "jev/api-key".sopsFile = self.lib.sharedSecrets;
          "services/minecraft/RCON_PASSWORD" = { };
          "services/nix-autobuild/deploy-key" = { };
          "services/nix-autobuild/private-deploy-key" = { };
          "services/anki-sync-server/password" = { };
        };
      };
    }

    self.nixosModules.nix-cache
    {
      services.nixCache.server.enable = true;
    }

    self.nixosModules.tailnet
    {
      services.tailnet = {
        enable = true;
        acceptDns = true;
      };
    }

    ./services/wohnungsfinder.nix
    {
      services.wohnungsfinder = {
        enable = true;
        ntfy = {
          topic = "wohnungen";
          tokenFile = config.sops.secrets."services/ntfy/publish-token".path;
        };
      };
    }

    ./services/ovwatch.nix
    {
      # Subscriptions live in StateDirectory, not here: publish "+spiderman
      # imax ov" to the ovwatch topic to watch a film, "?" to list, "-" to
      # drop. Notifications and commands share that one topic, so the token
      # needs rw on it (see oink's services/ntfy.nix).
      services.ovwatch = {
        enable = true;
        ntfy.tokenFile = config.sops.secrets."services/ntfy/publish-token".path;

        # Hall quality drives the score, adjusted by how much I like the place
        # and its reviews, minus what it costs me to get there. The feed never
        # says which hall a screening is in, so where a format does not pin it
        # (IMAX at UCI, 70mm at Zoo) the notification shows a range instead.
        scoring = {
          enable = true;
          cinemas = {
            "Zoo Palast" = {
              match = [ "zoo palast" ];
              bias = 9;
              review = 9.2;
              travel = 0.60;
              halls = [
                {
                  name = "Saal 1";
                  score = 8.9;
                  formats = [ "70mm" ];
                }
              ];
            };
            "UCI East Side Gallery" = {
              match = [ "east side gallery" ];
              review = 8.3;
              travel = 1.20;
              halls = [
                {
                  name = "Saal 1 IMAX";
                  score = 10.0;
                  bias = 7;
                  formats = [ "IMAX" ];
                }
                # iSense and ScreenX never appear in the feed's format field,
                # so a plain OV screening here is always a range across these.
                {
                  name = "Saal 2 iSense";
                  score = 8.0;
                  bias = 7;
                }
                {
                  name = "Saal 4 ScreenX";
                  score = 5.3;
                  bias = 4;
                }
              ];
            };
            "Kino International" = {
              match = [ "kino international" ];
              bias = 9;
              review = 9.2;
              travel = 0.30;
              halls = [
                {
                  name = "Saal 1";
                  score = 6.8;
                }
              ];
            };
            "CineStar CUBIX" = {
              match = [ "cubix" ];
              review = 3.3;
              travel = 0.12;
              halls = [
                {
                  name = "Saal 9";
                  score = 8.4;
                  bias = 6;
                }
                {
                  name = "Saal 7";
                  score = 6.4;
                  bias = 5;
                }
              ];
            };
            "Cineplex Alhambra" = {
              match = [ "alhambra" ];
              bias = 6;
              review = 5.8;
              travel = 0.0;
              halls = [
                {
                  name = "Saal 1";
                  score = 6.6;
                }
              ];
            };
            "CinemaxX Potsdamer Platz" = {
              match = [ "cinemaxx" ];
              bias = 6;
              review = 4.2;
              travel = 0.18;
              halls = [
                {
                  name = "Saal 7";
                  score = 7.2;
                }
                {
                  name = "Saal 3";
                  score = 6.9;
                }
              ];
            };
            "Kulturbrauerei" = {
              match = [ "kulturbrauerei" ];
              bias = 7;
              review = 5.0;
              travel = 0.0;
              halls = [
                {
                  name = "Saal 1";
                  score = 6.0;
                }
              ];
            };
            "Cineplex Neukoelln" = {
              match = [ "neuk" ];
              bias = 4;
              review = 4.2;
              travel = 0.72;
              halls = [
                {
                  name = "Saal 1";
                  score = 6.6;
                }
              ];
            };
            "Cineplex Titania" = {
              match = [ "titania" ];
              bias = 7;
              review = 5.8;
              travel = 1.68;
              halls = [
                {
                  name = "Saal 1";
                  score = 6.3;
                }
              ];
            };
          };
        };
      };
    }

    self.nixosModules.caddy-common

    self.nixosModules.btrfs-luks
    {
      disks.btrfsLuks = {
        enable = true;
        device = "/dev/nvme0n1";
        # Lanzaboote UKIs bundle kernel + initrd (~100 MB each), so 8
        # generations plus systemd-boot does not fit the 512M module default.
        espSize = "2G";
        swapSize = "8G";
        encryption = true;
        # Enrolled against the pcrlock policy with systemd-cryptenroll; slots 0
        # and 1 remain as passphrase recovery.
        tpm2Unlock = true;
        # The Minecraft world gets its own subvolume so it snapshots
        # independently of the rootfs and survives root rollbacks. "/media"
        # held the Jellyfin library until it moved to the HDD below; it is
        # now the NVMe scratch space (SABnzbd incomplete, later the transcode
        # cache), keeping its name so the existing subvolume is reused.
        extraSubvolumes = {
          "/media".mountpoint = "/srv/cache";
          "/minecraft".mountpoint = "/srv/minecraft";
        };
      };
    }

    self.nixosModules.boot
    {
      # Staged Secure Boot / measured boot rollout on this OptiPlex 7080:
      #
      #  1. Install with nixos-anywhere; LUKS opens from the passphrase passed
      #     via --disk-encryption-keys. That slot stays forever as recovery.
      #  2. BIOS -> Secure Boot -> Expert Key Management -> Delete All Keys, so
      #     the firmware is in Setup Mode (`bootctl status` -> "setup").
      #  3. type = "lanzaboote" plus autoGenerateKeys/autoEnrollKeys below; two
      #     reboots later `bootctl status` reports "enabled (user)".
      #  4. boot.lanzaboote.measuredBoot = { enable = true; pcrs = [ 0 4 7 ]; };
      #     Preflight with `systemd-pcrlock is-supported`.
      #  5. systemd-cryptenroll --tpm2-device=auto \
      #       --tpm2-pcrlock=/var/lib/systemd/pcrlock.json /dev/nvme0n1p2
      #     then set disks.btrfsLuks.tpm2Unlock = true above.
      #
      # pcrlock rather than raw --tpm2-pcrs: lanzaboote regenerates and re-signs
      # the policy on every rebuild, so kernel updates do not lock you out, and
      # PCR 4 covers the whole post-firmware chain via the lanzaboote stub.
      boot.custom = {
        enable = true;
        type = "lanzaboote";
        efiSupport = true;
        # Hard ceiling enforced by lanzaboote's measuredBoot assertion, which
        # tracks systemd-pcrlock's variant limit (systemd/systemd#41526).
        configurationLimit = 4;
      };

      # The BIOS "Delete All Keys" step left this board in Audit Mode
      # (SetupMode=1, AuditMode=1) rather than plain Setup Mode. systemd-boot
      # accepts both for enrollment, so this works as-is -- but note that
      # enrolling a PK from Audit Mode transitions to Deployed Mode, which
      # cannot be left from the OS. Redoing enrollment means another trip to
      # the BIOS to wipe keys.
      boot.lanzaboote = {
        autoGenerateKeys.enable = true;
        autoEnrollKeys = {
          enable = true;
          # sbctl only stages PK/KEK/db.auth onto the ESP; systemd-boot is what
          # actually writes them to firmware on the following boot. The reboot
          # is part of the mechanism, not a convenience.
          autoReboot = true;
        };

        # PCR 0 is firmware code, 4 the boot loader plus UKI, 7 the Secure Boot
        # policy. 1, 2 and 3 cover firmware configuration and option ROMs and
        # are documented as flaky, so they stay out. Consequence of including
        # 0: a BIOS update invalidates the policy and drops to the passphrase
        # prompt until Phase 5's cryptenroll is re-run. That is a fallback, not
        # a lockout -- LUKS slot 0 is never touched by any of this.
        measuredBoot = {
          enable = true;
          pcrs = [
            0
            4
            7
          ];
        };
      };
    }

    inputs.hardware.nixosModules.common-cpu-intel
    inputs.hardware.nixosModules.common-pc
    inputs.hardware.nixosModules.common-pc-ssd
    {
      # Inlined from nixos-hardware common/cpu/intel/comet-lake: that path has
      # no flake attr, and common-gpu-intel-comet-lake is deprecated
      # (nixos-hardware#992). The i5-10500 is Comet Lake.
      #
      # Display, decode and encode all run on the Arc A310 (DG2, 0000:04:00.0)
      # now; the UHD 630 is unused and meant to be disabled in the BIOS. No
      # i915.enable_guc: the old =2 (HuC only) was for Gen9.5 and applies to
      # every i915 device, so it also turned off GuC submission on DG2, whose
      # default already loads GuC + HuC.
      hardware.intelgpu = {
        # computeRuntime stays at the default (intel-compute-runtime, Gen12+),
        # which covers the Arc; OpenCL is what Jellyfin's tone mapping uses.
        # iHD only. The null default installs i965 alongside it, leaving VA-API
        # driver selection ambiguous.
        vaapiDriver = "intel-media-driver";
        # mediaRuntime stays at the vpl-gpu-rt default, which is the Arc's
        # oneVPL/QSV runtime.
      };
    }

    self.nixosModules.pipewire
    {
      # The TV is the only speaker and hangs off the Arc, whose HDMI audio is
      # its own card (DG2 Audio Controller, 0000:05:00.0; HDMI-A-4 is its
      # "HDMI 0" PCM). The onboard codec keeps only its mic input: ACP ranks
      # the analog jack above HDMI (prio 6500+ vs 5900), so leaving its output
      # up would make the headphone jack the default sink. Pinning names makes
      # selection deterministic across the TV being off/on-another-input at
      # boot, since find-preferred-profile matches on name only and ignores
      # availability.
      services.pipewire.wireplumber.extraConfig."99-tv-hdmi"."device.profile.priority.rules" = [
        {
          matches = [ { "device.name" = "alsa_card.pci-0000_05_00.0"; } ];
          actions.update-props.priorities = [ "output:hdmi-stereo" ];
        }
        {
          matches = [ { "device.name" = "alsa_card.pci-0000_00_1f.3"; } ];
          actions.update-props.priorities = [ "input:analog-stereo" ];
        }
      ];

      # Every TV mode change (refresh-rate / HDR switch at playback start)
      # drops the HDMI sink for a moment, and WirePlumber then MPRIS-pauses
      # every player that was linked to it, so the video sat paused right
      # after starting. The TV is the only output, so pausing on "output
      # removed" has nothing to protect.
      services.pipewire.wireplumber.extraConfig."99-no-pause-on-sink-loss"."wireplumber.settings" = {
        "linking.pause-playback" = false;
      };
    }
    (
      let
        hdmiSink = "alsa_output.pci-0000_05_00.0.hdmi-stereo";
        dialogSink = "effect_input.dialog";
        # Same gains for both sides; In 1 = own front, In 2 = center, In 3 = own surround.
        mix = name: {
          type = "builtin";
          label = "mixer";
          inherit name;
          control = {
            "Gain 1" = 1.0;
            "Gain 2" = 1.4;
            "Gain 3" = 0.5;
          };
        };
      in
      {
        # Opt-in "dialogue boost" output, toggled with SUPER+A (tv-dialog). The
        # projector is stereo-only, and PipeWire's own 5.1 downmix has no center
        # level, so voices drown under music and effects. This 5.1 sink downmixes
        # with the center (dialogue) at +3 dB and surrounds at -6 dB, LFE dropped,
        # where a standard downmix has the center at -3 dB. Stereo sources pass
        # through at unity gain because In 1 is 1.0.
        services.pipewire.extraConfig.pipewire."60-dialog-boost"."context.modules" = [
          {
            name = "libpipewire-module-filter-chain";
            # A broken graph must not take the whole daemon (all audio) down.
            flags = [ "nofail" ];
            args = {
              "node.description" = "Dialogue boost";
              "media.name" = "Dialogue boost";
              "filter.graph" = {
                nodes = [
                  {
                    type = "builtin";
                    label = "copy";
                    name = "c";
                  }
                  (mix "l")
                  (mix "r")
                ];
                links = [
                  {
                    output = "c:Out";
                    input = "l:In 2";
                  }
                  {
                    output = "c:Out";
                    input = "r:In 2";
                  }
                ];
                inputs = [
                  "l:In 1"
                  "r:In 1"
                  "c:In"
                  null
                  "l:In 3"
                  "r:In 3"
                ];
                outputs = [
                  "l:Out"
                  "r:Out"
                ];
              };
              "capture.props" = {
                "node.name" = dialogSink;
                "media.class" = "Audio/Sink";
                "audio.channels" = 6;
                "audio.position" = [
                  "FL"
                  "FR"
                  "FC"
                  "LFE"
                  "SL"
                  "SR"
                ];
              };
              "playback.props" = {
                "node.name" = "effect_output.dialog";
                "node.passive" = true;
                "audio.channels" = 2;
                "audio.position" = [
                  "FL"
                  "FR"
                ];
                "target.object" = hdmiSink;
                "stream.dont-remix" = true;
              };
            };
          }
        ];

        # Upmix is on by default (psd): a stereo stream sent to the 5.1 sink
        # above would get a synthesized center, which the boost then raises,
        # changing music. With it off, stereo lands on FL/FR only. Mono -> stereo
        # is unaffected. The HDMI sink is stereo, so nothing else ever upmixes.
        services.pipewire.extraConfig.client."60-no-upmix"."stream.properties"."channelmix.upmix" = false;
        services.pipewire.extraConfig.pipewire-pulse."60-no-upmix"."stream.properties"."channelmix.upmix" =
          false;

        # Moves the default output; WirePlumber persists it and moves streams
        # that follow the default. Each sink keeps its own volume.
        environment.systemPackages = [
          (pkgs.writeShellApplication {
            name = "tv-dialog";
            runtimeInputs = [
              pkgs.pipewire
              pkgs.libnotify
              pkgs.gnugrep
            ];
            # `tv-dialog status` prints on or off, for the TV's ring menu.
            text = ''
              if pw-metadata 0 default.configured.audio.sink | grep -q '"${dialogSink}"'; then
                target=${hdmiSink} state=off
              else
                target=${dialogSink} state=on
              fi
              if [ "''${1:-}" = status ]; then
                [ "$state" = off ] && echo on || echo off
                exit 0
              fi
              pw-metadata 0 default.configured.audio.sink "{\"name\":\"$target\"}" Spa:String:JSON >/dev/null
              notify-send -t 2000 "Dialogue boost $state" || true
            '';
          })
        ];
      }
    )
    self.nixosModules.users.tv
    self.nixosModules.nix

    # knoff is the comfortable remote login: shell, editor and cj, no desktop.
    self.nixosModules.users.knoff-base
    self.nixosModules.fish
    self.nixosModules.sshd
    {
      users.users.knoff = {
        isNormalUser = true;
        shell = pkgs.fish;
        # Reads the journal. No wheel and no sudo: administer the box as root
        # over ssh.
        extraGroups = [ "systemd-journal" ];
        openssh.authorizedKeys.keys = [
          self.lib.ssh.user.framework13
          self.lib.ssh.user.thinkpad-work
        ];
      };

      # fish.nix points EDITOR and VISUAL at vi, which only knoff's profile has
      # on this host: root and tv keep nano, knoff gets nvim for both.
      environment.variables = {
        EDITOR = lib.mkForce "nano";
        VISUAL = lib.mkForce "nano";
      };
      home-manager.users.knoff.home.sessionVariables.VISUAL = "nvim";

      # The proxy this host already serves (services/ai.nix), by the same URL
      # desktop uses, so cj needs no login of its own here.
      home-manager.users.knoff.programs.cj.proxyUrl = "https://optiplex.tail.niko.ink/ai-raw/v1";

      # cj reads the key from /run/secrets/jev/api-key. Owner rather than the
      # `users` group jegrep.nix opens it to: tv is in that group.
      sops.secrets."jev/api-key".owner = "knoff";

      # modules/shell.nix exports every shell_environment/ secret into knoff's
      # shell; this one is what nvim's rhizome talks to notes.niko.ink with.
      sops.secrets."shell_environment/RHIZOME_TOKEN" = {
        owner = "knoff";
        sopsFile = self.lib.sharedSecrets;
      };
    }

    {
      # Mount plugged-in drives at /media/<label> instead of
      # /run/media/tv/<label>: that parent is ACL'd to tv only, so the
      # jellyfin user could not reach them (see the "External drives"
      # library in services/usenet.nix).
      services.udisks2.mountOnMedia = true;
      services.udisks2.enable = true;
      services.gvfs.enable = true;
      services.devmon.enable = true;
    }

    {
      # Kingston XS2000 USB SSD: LUKS + btrfs receive target for the Minecraft
      # world (services/minecraft-snapshots.nix). The keyfile lives on the
      # TPM-unlocked root fs; a passphrase slot is the off-host recovery path.
      # nofail everywhere: a dead or unplugged drive must never block boot,
      # it only fails btrbk-minecraft-usb, which alerts via ntfy.
      #
      # The internal 4TB HDD is the media library (/srv/media), LUKS with the
      # same keyfile-on-root arrangement but no passphrase slot: everything on
      # it can be downloaded again. nofail so a dead disk does not block boot;
      # the media services carry RequiresMountsFor=/srv/media (usenet.nix) so
      # they stay down instead of filling the empty mountpoint on the NVMe.
      environment.etc.crypttab.text = ''
        backup /dev/disk/by-id/usb-Kingston_XS2000_50026B7283103E35-0:0 /root/backup-usb.key nofail,x-systemd.device-timeout=10s
        media /dev/disk/by-id/ata-Hitachi_HUS724040ALE641_PAH6593S-part1 /root/media-hdd.key nofail,x-systemd.device-timeout=30s
      '';
      fileSystems."/srv/media" = {
        device = "/dev/mapper/media";
        fsType = "btrfs";
        # No compress: video does not shrink, it would only burn CPU.
        options = [
          "nofail"
          "noatime"
          "x-systemd.device-timeout=30s"
        ];
      };
      fileSystems."/mnt/backup" = {
        device = "/dev/mapper/backup";
        fsType = "btrfs";
        options = [
          "nofail"
          "noatime"
          "compress=zstd"
          "x-systemd.device-timeout=10s"
        ];
      };
      # Otherwise udisks/devmon also mount it under /media, where Jellyfin
      # and anyone browsing drives would see the raw snapshots.
      services.udev.extraRules = ''
        ENV{ID_SERIAL_SHORT}=="50026B7283103E35", ENV{UDISKS_IGNORE}="1"
        ENV{DM_NAME}=="backup", ENV{UDISKS_IGNORE}="1"
        ENV{DM_NAME}=="media", ENV{UDISKS_IGNORE}="1"
      '';
    }

    {
      # Not pulling in self.nixosModules.misc for this: it also flips on
      # printing/avahi/networkmanager/fwupd (all mkDefault, but all unwanted
      # on a TV box). ghostty.nix hardcodes FiraCode Nerd Font Mono and
      # nothing here installed it, so the terminal silently fell back and
      # every nerd-font glyph (starship, icons) rendered as tofu.
      programs.dconf.enable = true;

      fonts = {
        enableDefaultPackages = true;
        packages = with pkgs; [
          noto-fonts
          noto-fonts-cjk-sans
          noto-fonts-color-emoji
          liberation_ttf
          nerd-fonts.fira-code
        ];
        fontconfig.defaultFonts.monospace = [ "FiraCode Nerd Font Mono" ];
      };
    }

    {
      # Idle and power policy live in modules/users/tv/power.nix.
      home-manager.users.${user} = {
        systemd.user.services.sway-audio-idle-inhibit = {
          Unit = {
            Description = "Inhibit idle when audio is playing";
            After = [ "graphical-session.target" ];
            PartOf = [ "graphical-session.target" ];
          };
          Service = {
            ExecStart = "${pkgs.sway-audio-idle-inhibit}/bin/sway-audio-idle-inhibit";
            Restart = "on-failure";
            RestartSec = 5;
          };
          Install.WantedBy = [ "graphical-session.target" ];
        };
      };
    }

    self.nixosModules.hyprland
    self.nixosModules.noctalia
    {
      # extraPackages is owned by hardware.intelgpu above; listing drivers here
      # too just duplicates them and re-adds i965.
      hardware.graphics = {
        enable = true;
        enable32Bit = true;
      };

      services = {
        xserver.displayManager.startx.enable = false;
        getty.autologinUser = user;
        greetd = {
          enable = true;
          settings = {
            default_session = {
              command = "uwsm start hyprland-uwsm.desktop";
              inherit user;
            };
          };
        };
        seatd = {
          enable = true;
          inherit user;
        };
      };

      users.users.${user} = {
        isNormalUser = true;
        # No wheel and no sudo: greetd logs this account in on the living-room
        # screen by itself. Administer the box as root over ssh.
        extraGroups = [
          "render"
          "seat"
          "video"
          "audio"
          "input"
          "networkmanager"
          "dialout"
          "plugdev"
        ];
      };

      environment.systemPackages = with pkgs; [
        libdrm
        mesa-demos
        vulkan-tools

        wl-clipboard
        xdg-utils
        dwl
        mpv

        bluetuith
        bluez-tools
        bluez-alsa
        wireshark

        spotify
        sway-audio-idle-inhibit
      ];
    }

    {
      hardware.steam-hardware.enable = true;

      services.pipewire.alsa.support32Bit = true;
    }
  ];

  services.dbus.enable = true;

  hardware = {
    uinput.enable = true;
    enableRedistributableFirmware = true;
  };

  nix.settings.auto-optimise-store = true;

  # rpi-4b-plus (aarch64) has nix.settings.max-jobs = 0 and dispatches every
  # build to optiplex via services.nixCache.builder -- there is no native
  # aarch64 machine behind it. QEMU emulation is what lets optiplex actually
  # realise toplevel/rpi-4b-plus, both for nix-autobuild's weekly cacheJobs
  # build and for the Pi's own on-demand switches.
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  # --skip-cached means nix-autobuild only ever stores the delta over
  # cache.nixos.org, so this is deliberately more aggressive than a typical
  # workstation's monthly gc: the dated gcroots it leaves behind (see
  # nix-autobuild.nix) are what actually protects the last few weeks of
  # builds, not this.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  services.nixAutobuild = {
    enable = true;
    deployKeyFile = config.sops.secrets."services/nix-autobuild/deploy-key".path;
    extraDeployKeys."knoc-off/private-inputs" =
      config.sops.secrets."services/nix-autobuild/private-deploy-key".path;
    ntfyTokenFile = config.sops.secrets."services/ntfy/publish-token".path;
  };

  # Minecraft's game port is not listed here: services/minecraft.nix opens it
  # via extraCommands scoped to Gate's source address, since a port range or
  # interface rule would admit the whole tailnet.
  networking.firewall = {
    enable = true;
    allowedTCPPortRanges = [
      {
        from = 1714;
        to = 1764;
      }
    ];
    allowedUDPPortRanges = [
      {
        from = 1714;
        to = 1764;
      }
    ];
  };

  # No i915 kernelParams/kernelModules needed here: hardware.intelgpu puts i915
  # in the initrd (loadInInitrd defaults true).
  # No HDMI-CEC on this box: neither Intel GPU exposes a CEC adapter, and the
  # Club3D CAC-1080 on DP-4 does not tunnel it (DPCD 0x3000 reads 0). The
  # projector is driven over the LAN instead, see modules/users/tv/power.nix.

  time.timeZone = "Europe/Berlin";

  # Shared by every tailnet-only vhost (anki.nix, services/ai.nix): DNS-01
  # via caddy-common needs no inbound :80, so only :443 on the tailscale
  # interface has to open.
  services.caddy.enable = true;
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 443 ];

  environment.systemPackages = [
    pkgs.curl
    pkgs.gitMinimal
    self.packages.${pkgs.stdenv.hostPlatform.system}.marki
    self.packages.${pkgs.stdenv.hostPlatform.system}.session-env
    # inputs.nixgl.packages.x86_64-linux.nixGLIntel
  ];

  users.users.root.openssh.authorizedKeys.keys =
    let
      # Not `user`: that name is taken by the "tv" binding at the top of this file.
      userKeys = self.lib.ssh.user;
    in
    [
      userKeys.framework13
      userKeys.thinkpad-work
    ];

  system.stateVersion = "26.05";
}
