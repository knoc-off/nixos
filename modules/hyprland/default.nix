{
  ...
}:
{
  nixos =
    {
      lib,
      pkgs,
      upkgs,
      ...
    }:
    {
      programs.hyprland = {
        enable = true;
        # Plugins are ABI-locked to the exact hyprland they load into, and the
        # third-party ones only compile against HEAD-ish releases, so the
        # compositor and portal come from upkgs alongside them.
        package = upkgs.hyprland;
        portalPackage = upkgs.xdg-desktop-portal-hyprland;
        withUWSM = true;
      };

      security.polkit.enable = true;

      # programs.uwsm puts uwsm's session units into /etc/systemd/user via
      # systemd.packages, so switch-to-configuration treats them as its own and
      # stops/starts them whenever the uwsm store path changes -- which happens
      # on any nixpkgs bump that rebuilds uwsm, since ExecStart= embeds the path.
      # Stopping wayland-session-bindpid@ fires its
      # OnSuccess=wayland-session-shutdown.target, i.e. a full session teardown,
      # which systemd then refuses ("Found ordering cycle ... Unable to break
      # cycle") while wayland-wm-env@'s ExecStopPost has already run cleanup-env
      # and wiped WAYLAND_DISPLAY/XDG_* from the user manager. Net result: a
      # half-torn-down session and activation exit code 4.
      systemd.user.services = lib.genAttrs [
        "wayland-session-bindpid@"
        "wayland-wm@"
        "wayland-wm-app-daemon"
        "wayland-session-waitenv"
      ] (_: {
        # These units come from the uwsm package, not from NixOS, so the
        # override has to be a drop-in rather than a replacement file.
        overrideStrategy = "asDropin";
        restartIfChanged = false;
        # A NixOS service drop-in defaults to injecting Environment=PATH/
        # LOCALE_ARCHIVE/TZDIR. Drop-ins are parsed after the main unit, so
        # those would win over uwsm's EnvironmentFile=%t/uwsm/env_session.conf
        # and hand the compositor a stub PATH. Only X-RestartIfChanged is wanted.
        environment = lib.mkForce { };
        path = lib.mkForce [ ];
      });

      environment.systemPackages = [
        pkgs.wl-clipboard
        pkgs.xdg-utils
        # Replaces the portal's built-in Qt share picker -- see the xdph.conf
        # comment on the home side. slurp is what the picker shells out to for
        # region selection, so it has to be on the session PATH.
        upkgs.hyprland-preview-share-picker
        pkgs.slurp
      ];

      xdg.portal = {
        enable = true;
        extraPortals = [ pkgs.xdg-desktop-portal-gtk ];
        config.common.default = [
          "hyprland"
          "gtk"
        ];
      };

      environment.sessionVariables.NIXOS_OZONE_WL = "1";

      # The portal's bundled hyprland-share-picker is Qt, and it segfaults
      # whenever the session's Qt style plugin was built against a different
      # qtbase patch release than the portal: loading it recurses forever in
      # QProxyStyle::standardPalette until the stack blows. That is not a
      # hypothetical -- the portal comes from upkgs (qtbase 6.11.2) while
      # stylix's qt target pulls Kvantum/qt6ct from stable pkgs (6.11.1), and
      # QT_STYLE_OVERRIDE=kvantum makes the picker load the mismatched plugin.
      # The crash surfaces as "you must give permission" in the client, because
      # the portal reports the dead picker as a denial.
      #
      # Rather than keep the two Qt stacks in lockstep forever, the picker is
      # swapped for a GTK4 one (hyprland-preview-share-picker) which has no Qt
      # plugin path to get wrong. Wired up via xdph.conf on the home side.
    };

  home =
    {
      inputs,
      config,
      lib,
      pkgs,
      upkgs,
      self,
      ...
    }:
    let
      inherit (self.lib) color-lib theme;
      system = pkgs.stdenv.hostPlatform.system;
      noctaliaCmd = lib.getExe config.programs.noctalia.package;
      noctalia = cmd: "${noctaliaCmd} msg ${cmd}";

      # TODO: derive from monitor physical size/resolution instead of hardcoding,
      # if a reliable source for panel DPI turns up (hyprctl doesn't expose it).
      displayScale = 1.171339564;

      mainMod = "SUPER";

      # Each plugin file is self-contained: it builds its package and owns its
      # Lua (load + settings + binds/gestures). We concatenate the fragments into
      # hypr/plugins.lua, which hyprland.lua requires.
      hyprPlugins = [
        (import ./plugins/kinetic-scroll.nix { inherit pkgs upkgs lib; })
        (import ./plugins/scroll-overview.nix {
          inherit
            pkgs
            upkgs
            lib
            mainMod
            ;
        })
      ];

      pluginsLua = pkgs.writeText "plugins.lua" (lib.concatMapStringsSep "\n" (p: p.lua) hyprPlugins);

      nixEnvLua = pkgs.writeText "nix-env.lua" ''
        local M = {}
        M.noctalia = "${noctaliaCmd}"
        M.wpctl = "${pkgs.wireplumber}/bin/wpctl"
        M.brightnessctl = "${lib.getExe pkgs.brightnessctl}"
        M.playerctl = "${lib.getExe pkgs.playerctl}"
        M.qs_overview_cmd = "echo 'no'"
        M.display_scale = ${toString displayScale}
        M.monitor_position = "${config.hyprland.monitorPosition}"
        -- base16 (dark) as bare hex, e.g. "rgb(" .. env.theme.base0C .. ")"
        M.theme = { ${
          lib.concatMapStringsSep ", " (n: ''${n} = "${theme.dark.${n}}"'') (
            lib.filter (lib.hasPrefix "base") (lib.attrNames theme.dark)
          )
        } }
        return M
      '';
    in
    {
      imports = [
        {
          options.hyprland.monitorPosition = lib.mkOption {
            type = lib.types.str;
            default = "auto-center-up";
            description = ''
              Position of monitors other than eDP-1. auto-center-up is relative
              to eDP-1, so hosts without one need "auto" -- otherwise the monitor
              lands at negative coords and XWayland games mis-warp the pointer.
            '';
          };
        }
      ];

      # XWayland renders at 96 DPI without this -- compositor upscales (blurry)
      xresources.properties."Xft.dpi" = builtins.floor (96 * displayScale);

      services.hypridle = {
        enable = true;
        settings = {
          general = {
            lock_cmd = "${noctaliaCmd} msg session lock"; # triggered by loginctl lock-session
            before_sleep_cmd = "loginctl lock-session"; # always lock before sleep
            after_sleep_cmd = "hyprctl dispatch 'hl.dsp.dpms({ action = \"enable\" })'"; # restore monitors after wake
          };

          listener = [
            {
              timeout = 300; # 5 minutes
              on-timeout = "loginctl lock-session";
            }
            {
              timeout = 600; # 10 minutes
              on-timeout = "hyprctl dispatch 'hl.dsp.dpms({ action = \"disable\" })'";
              on-resume = "hyprctl dispatch 'hl.dsp.dpms({ action = \"enable\" })'";
            }
            {
              timeout = 1800; # 30 minutes
              on-timeout = "${pkgs.systemd}/bin/systemctl suspend";
            }
          ];
        };
      };

      wayland.windowManager.hyprland = {
        enable = true;
        package = upkgs.hyprland;
        systemd.enable = false; # UWSM handles session/systemd integration

        configType = "lua";
      };

      xdg.configFile."hypr/hyprland.lua".source = ./hyprland.lua;
      xdg.configFile."hypr/nix-env.lua".source = nixEnvLua;
      xdg.configFile."hypr/plugins.lua".source = pluginsLua;

      # Point xdg-desktop-portal-hyprland at the GTK4 picker instead of its
      # bundled Qt one, which crashes on the Qt patch-version split between the
      # upkgs portal and stylix's stable Qt stack (see the NixOS side).
      # Absolute store path, not a bare binary name: the portal unit ships an
      # empty Environment= and would otherwise depend on the user manager's
      # inherited PATH.
      xdg.configFile."hypr/xdph.conf".text = ''
        screencopy {
          custom_picker_binary = ${lib.getExe upkgs.hyprland-preview-share-picker}
        }
      '';

      home.activation.seedHyprUserConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        target="$HOME/.config/hypr/user.lua"
        if [ ! -f "$target" ]; then
          install -Dm644 ${./user-default.lua} "$target"
        fi
      '';

      systemd.user.services.workspace-wallpaper-daemon =
        let
          inherit (color-lib) setOkhslLightness setOkhslSaturation adjustOkhslHue;

          wsColors = theme.dark.workspaceColors;
          numWsColors = builtins.length wsColors;

          # v5's custom-palette loader only recognises this exact camelCase
          # "m"-prefixed key set, nested under a `dark` (and optionally
          # `light`) key -- see the base16Palette comment in modules/noctalia/default.nix
          # for how this was verified against the parser source. Only `dark`
          # is emitted here since this whole feature is dark-theme-only
          # (theme.dark.workspaceColors has no light counterpart).
          #
          # `terminal` is required, not optional -- see the comment on
          # mkPaletteMode in modules/noctalia/default.nix. Without it,
          # parseCommunityPaletteJson rejects the whole mode and every
          # workspace silently falls back to the builtin palette.
          mkWsPalette =
            wsHex:
            let
              base = "#${wsHex}";
              # Primary accent: bright, saturated version of the workspace hue
              primary = "#${setOkhslLightness 0.65 (setOkhslSaturation 0.85 base)}";
              secondary = "#${setOkhslLightness 0.60 (setOkhslSaturation 0.70 (adjustOkhslHue 0.08 base))}";
              tertiary = "#${setOkhslLightness 0.60 (setOkhslSaturation 0.70 (adjustOkhslHue (-0.12) base))}";
              error = "#${theme.dark.base08}";
              surface = "#${theme.dark.base00}";
              surfaceVar = "#${theme.dark.base01}";
              onSurface = "#${theme.dark.base05}";
              onSurfVar = "#${theme.dark.base04}";
              outline = "#${theme.dark.base03}";
              hover = "#${theme.dark.base02}";
              onBg = "#${theme.dark.base00}";
              onHover = "#${theme.dark.base06}";
            in
            builtins.toJSON {
              dark = {
                mPrimary = primary;
                mOnPrimary = onBg;
                mSecondary = secondary;
                mOnSecondary = onBg;
                mTertiary = tertiary;
                mOnTertiary = onBg;
                mError = error;
                mOnError = onBg;
                mSurface = surface;
                mOnSurface = onSurface;
                mSurfaceVariant = surfaceVar;
                mOnSurfaceVariant = onSurfVar;
                mOutline = outline;
                mShadow = "#000000";
                mHover = hover;
                mOnHover = onHover;
                terminal = {
                  normal = {
                    black = surface;
                    red = error;
                    green = "#${theme.dark.base0B}";
                    yellow = "#${theme.dark.base0A}";
                    blue = secondary;
                    magenta = tertiary;
                    cyan = primary;
                    white = onSurface;
                  };
                  bright = {
                    black = outline;
                    red = error;
                    green = "#${theme.dark.base0B}";
                    yellow = "#${theme.dark.base0A}";
                    blue = secondary;
                    magenta = tertiary;
                    cyan = primary;
                    white = "#${theme.dark.base07}";
                  };
                  foreground = onSurface;
                  background = surface;
                  cursor = "#${theme.dark.base09}";
                  cursorText = onBg;
                  selectionFg = onHover;
                  selectionBg = hover;
                };
              };
            };

          # Generate solid-color PNG files and named custom-palette JSONs at
          # build time. Palette files are copied into
          # ~/.config/noctalia/palettes/ver-<i>.json at daemon start (v5 only
          # discovers palettes that live there, per customPalettePath in
          # custom_palettes.cpp) and selected at runtime with `msg
          # color-scheme-set custom ws-<i>` -- v4's approach of overwriting one
          # mutable colors.json in place has no v5 equivalent; there is no
          # "just write the active palette" IPC call anymore, only "switch to
          # a palette that already exists on disk by name".
          workspaceWallpapers =
            pkgs.runCommand "workspace-wallpapers"
              {
                nativeBuildInputs = [ pkgs.imagemagick ];
              }
              ''
                mkdir -p $out
                ${lib.concatImapStringsSep "\n" (i: color: ''
                  magick -size 256x256 xc:'#${color}' $out/ws-${toString i}.png
                  echo '${mkWsPalette color}' > $out/ws-${toString i}.json
                '') wsColors}
              '';

          # Daemon script: listens for Hyprland workspace changes, sets wallpaper + colors per-monitor
          # hyprctl clients -> the ws-peek payload (format: modules/noctalia/ws-peek/peek.luau).
          # $mon is the focused monitor's `hyprctl monitors` entry. Windows
          # keep Hyprland's geometry, moved so the monitor's usable area
          # (`view`: logical size minus `reserved`, which is left, top, right,
          # bottom) starts at 0,0. Outputs nothing when there is no window to show.
          wsPeekLayout = pkgs.writeText "ws-peek-layout.jq" ''
            $mon.reserved as [$l, $t, $r, $b]
            | (if $mon.transform % 2 == 1 then [$mon.height, $mon.width] else [$mon.width, $mon.height] end
               | map(. / $mon.scale)) as [$w, $h]
            | $mon.activeWorkspace.id as $ws
            | [ .[] | select(.mapped and (.hidden | not) and .workspace.id > 0)
                    | select(if $mode == "map" then .monitor == $mon.id else .workspace.id == $ws end) ]
            | group_by(.workspace.id)
            | map({ id: .[0].workspace.id, active: (.[0].workspace.id == $ws),
                    wins: (sort_by(.floating) | map({
                      addr: .address, class, focused: (.focusHistoryID == 0), floating,
                      x: (.at[0] - $mon.x - $l), y: (.at[1] - $mon.y - $t), w: .size[0], h: .size[1] })) })
            | if length == 0 then empty
              else { mode: $mode, view: { w: ($w - $l - $r), h: ($h - $t - $b) }, ws: . } end
          '';

          workspaceWallpaperDaemon = pkgs.writeShellScript "workspace-wallpaper-daemon" ''
            set -euo pipefail

            NOCTALIA="${noctaliaCmd}"
            WALLPAPER_DIR="${workspaceWallpapers}"
            PALETTE_DIR="$HOME/.config/noctalia/palettes"
            NUM_COLORS=${toString numWsColors}

            mkdir -p "$PALETTE_DIR"
            for f in "$WALLPAPER_DIR"/ws-*.json; do
              cp -f "$f" "$PALETTE_DIR/$(basename "$f")"
            done

            # Map workspace ID to index (1-indexed, wraps with modulo)
            ws_index() {
              local ws_id=$1
              echo $(( ((ws_id - 1) % NUM_COLORS) + 1 ))
            }

            # Set wallpaper for a specific monitor based on its active workspace
            update_monitor() {
              local monitor=$1
              local ws_id=$2
              local idx
              idx=$(ws_index "$ws_id")
              "$NOCTALIA" msg wallpaper-set "$monitor" "$WALLPAPER_DIR/ws-''${idx}.png" &
            }

            # Update the color palette based on the focused monitor's workspace
            update_colors() {
              local ws_id=$1
              local idx
              idx=$(ws_index "$ws_id")
              "$NOCTALIA" msg color-scheme-set custom "ws-''${idx}"
            }

            # Sync all monitors on startup
            sync_all() {
              local focused_ws=""
              ${upkgs.hyprland}/bin/hyprctl monitors -j | ${pkgs.jq}/bin/jq -r '.[] | "\(.name) \(.activeWorkspace.id) \(.focused)"' | while read -r mon ws focused; do
                update_monitor "$mon" "$ws"
                if [ "$focused" = "true" ]; then
                  update_colors "$ws"
                fi
              done
            }

            # ws-peek (modules/noctalia/ws-peek): the strip shows the active
            # workspace's windows for a moment (the plugin hides it); while
            # scroll-overview is open (its "scrolloverview" submap is active)
            # the map shows every workspace on the focused monitor instead.
            # Each is a layer with one instance per output, driven over
            # plugin IPC: <entry> <output | all> <show | update | hide> [payload].
            STRIP="niko/ws-peek:strip"
            MAP="niko/ws-peek:map"
            map_open=0
            peek_mon=""
            # When the strip hides itself, in microseconds (HIDE_MS in peek.luau);
            # each show or update pushes it back, there and here.
            peek_until=0
            peek_msg() {
              "$NOCTALIA" msg plugin "$@" >/dev/null 2>&1 || true
            }
            # peek [update]: "update" only redraws a strip that is showing.
            peek() {
              local event=''${1:-show} mon_json mon mode entry payload now=''${EPOCHREALTIME/./}
              # Updates come on every drag step and layout scroll; skip the
              # hyprctl/jq round trip while nothing is showing.
              # shortcut: a strip kept up by hovering past this estimate stops
              # updating until the next show; track the plugin's real state if that matters.
              if [ "$event" = update ] && [ "$map_open" = 0 ] && [ "$now" -ge "$peek_until" ]; then
                return 0
              fi
              mon_json=$(${upkgs.hyprland}/bin/hyprctl -j monitors | ${pkgs.jq}/bin/jq -c 'map(select(.focused))[0] // empty') || return 0
              [ -n "$mon_json" ] || return 0
              mon=$(${pkgs.jq}/bin/jq -r .name <<<"$mon_json")
              if [ "$map_open" = 1 ]; then mode=map entry=$MAP event=show; else mode=strip entry=$STRIP; fi
              # Focus moved to another monitor: clear the one it left.
              if [ "$mon" != "$peek_mon" ]; then
                peek_msg "$STRIP" all hide
                peek_msg "$MAP" all hide
                peek_mon=$mon
              fi
              payload=$(${upkgs.hyprland}/bin/hyprctl -j clients | ${pkgs.jq}/bin/jq -c -f ${wsPeekLayout} \
                --arg mode "$mode" --argjson mon "$mon_json") || return 0
              if [ -z "$payload" ]; then
                peek_msg "$entry" all hide
                return 0
              fi
              peek_msg "$entry" "$mon" "$event" "$payload"
              if [ "$mode" = strip ]; then peek_until=$((now + 2600000)); fi
            }

            # Wait for noctalia to be ready
            for i in $(seq 1 30); do
              if "$NOCTALIA" msg status >/dev/null 2>&1; then
                break
              fi
              sleep 1
            done

            sync_all

            # Listen for Hyprland IPC events
            ${pkgs.socat}/bin/socat -U - "UNIX-CONNECT:$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock" | while IFS= read -r line; do
              case "$line" in
                workspacev2\>\>*)
                  # workspacev2>>ID,NAME - active workspace changed, update the focused monitor
                  peek
                  ws_id="''${line#workspacev2>>}"
                  ws_id="''${ws_id%%,*}"
                  focused_mon=$(${upkgs.hyprland}/bin/hyprctl monitors -j | ${pkgs.jq}/bin/jq -r '.[] | select(.focused) | .name')
                  if [ -n "$focused_mon" ] && [ "$ws_id" -gt 0 ] 2>/dev/null; then
                    update_monitor "$focused_mon" "$ws_id"
                    update_colors "$ws_id"
                  fi
                  ;;
                focusedmon\>\>*)
                  # focusedmon>>MONNAME,WSID - focus moved to a different monitor
                  peek
                  payload="''${line#focusedmon>>}"
                  mon="''${payload%%,*}"
                  ws_id="''${payload#*,}"
                  if [ -n "$mon" ] && [ "$ws_id" -gt 0 ] 2>/dev/null; then
                    update_monitor "$mon" "$ws_id"
                    update_colors "$ws_id"
                  fi
                  ;;
                moveworkspacev2\>\>*)
                  # moveworkspacev2>>WSID,WSNAME,MONNAME - workspace moved to different monitor
                  payload="''${line#moveworkspacev2>>}"
                  ws_id="''${payload%%,*}"
                  rest="''${payload#*,}"
                  mon="''${rest#*,}"
                  if [ -n "$mon" ] && [ "$ws_id" -gt 0 ] 2>/dev/null; then
                    update_monitor "$mon" "$ws_id"
                  fi
                  ;;
                openwindow\>\>*|closewindow\>\>*|movewindowv2\>\>*)
                  # The set of windows changed.
                  peek
                  ;;
                custom\>\>wspeek)
                  # A window moved, resized or got focus (the 50ms fingerprint
                  # timer in hyprland.lua): drags, layout scrolls, reordered
                  # columns. Redraws what is showing; never pops the strip up.
                  peek update
                  ;;
                submap\>\>scrolloverview)
                  # scroll-overview opened (modules/hyprland/plugins/scroll-overview.nix)
                  map_open=1
                  peek_msg "$STRIP" all hide
                  peek
                  ;;
                submap\>\>*)
                  if [ "$map_open" = 1 ]; then
                    map_open=0
                    peek_msg "$MAP" all hide
                  fi
                  ;;
                monitoraddedv2\>\>*)
                  # New monitor connected - sync all
                  sleep 1
                  sync_all
                  ;;
              esac
            done
          '';
        in
        {
          Unit = {
            Description = "Hyprland workspace wallpaper and color daemon";
            After = [
              "noctalia.service"
              "graphical-session.target"
            ];

            PartOf = [ "graphical-session.target" ];
            ConditionEnvironment = "HYPRLAND_INSTANCE_SIGNATURE";
          };
          Service = {
            ExecStart = "${workspaceWallpaperDaemon}";
            Restart = "on-failure";
            RestartSec = 2;
          };
          Install.WantedBy = [ "graphical-session.target" ];
        };
    };
}
