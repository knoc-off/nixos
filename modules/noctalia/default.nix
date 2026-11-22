# Noctalia v5. This is a deliberately minimal integration -- a fresh start
# rather than a port of the v4 config.
#
# v5 is a native rewrite (meson/C++, OpenGL ES); the quickshell/QML era is
# over. Nothing from the v4 setup survives contact with it:
#
#   - the package no longer takes `calendarSupport` (or any of the old
#     feature flags); optional deps are resolved by the upstream package
#   - plugins are Luau with a versioned API, not QML, so the three local
#     QML plugins could only be rewritten, not ported. Dropped.
#   - settings are TOML with snake_case keys, not camelCase JSON, and the
#     module now takes an attrset it converts via tomlFormat
#   - `colors` and `pluginSettings` are gone; theming is `customPalettes`
#   - the binary and the HM option are `noctalia`, not `noctalia-shell`
#
# Settings are kept to the few things that are genuinely ours (theme colors,
# bar position). Everything else is left at upstream defaults and tuned at
# runtime through the settings UI, which v5 persists itself -- re-encoding the
# whole schema in Nix is what made the v4 module 700 lines and what made every
# upstream bump a breaking change.
{ inputs, self }:
let
  inherit (self.lib) theme;

  # v5's custom-palette loader (src/theme/cli.cpp: parseFixedPaletteJson)
  # only recognises this exact camelCase, "m"-prefixed key set nested under
  # `dark`/`light` -- verified by reading the parser directly, since it isn't
  # documented anywhere the schema is spelled out completely. Getting a key
  # wrong doesn't error, it just falls back to magenta for that role.
  #
  # `terminal` is NOT optional despite the name suggesting it's just for
  # terminal-app theming: src/theme/theme_service.cpp's
  # parseCommunityPaletteJson (the function that actually backs runtime
  # `color-scheme-set custom <name>`, not just the `cli.cpp` fixed-palette
  # path) requires `readModeTerminalJson` to succeed for the *whole mode* to
  # parse. Omit it and the entire custom palette is rejected -- Noctalia logs
  # "custom palette 'X' not found or invalid; falling back to builtin" and
  # silently reverts to the builtin palette. Verified by reading the parser.
  mkPaletteMode = t: {
    mPrimary = "#${t.base0C}";
    mOnPrimary = "#${t.base00}";
    mSecondary = "#${t.base0D}";
    mOnSecondary = "#${t.base00}";
    mTertiary = "#${t.base0E}";
    mOnTertiary = "#${t.base00}";
    mError = "#${t.base08}";
    mOnError = "#${t.base00}";
    mSurface = "#${t.base00}";
    mOnSurface = "#${t.base05}";
    mSurfaceVariant = "#${t.base01}";
    mOnSurfaceVariant = "#${t.base04}";
    mOutline = "#${t.base03}";
    mShadow = "#000000";
    terminal = {
      normal = {
        black = "#${t.base00}";
        red = "#${t.base08}";
        green = "#${t.base0B}";
        yellow = "#${t.base0A}";
        blue = "#${t.base0D}";
        magenta = "#${t.base0E}";
        cyan = "#${t.base0C}";
        white = "#${t.base06}";
      };
      bright = {
        black = "#${t.base03}";
        red = "#${t.base08}";
        green = "#${t.base0B}";
        yellow = "#${t.base0A}";
        blue = "#${t.base0D}";
        magenta = "#${t.base0E}";
        cyan = "#${t.base0C}";
        white = "#${t.base07}";
      };
      foreground = "#${t.base05}";
      background = "#${t.base00}";
      cursor = "#${t.base09}";
      cursorText = "#${t.base00}";
      selectionFg = "#${t.base06}";
      selectionBg = "#${t.base02}";
    };
  };

  base16Palette = {
    dark = mkPaletteMode theme.dark;
    light = mkPaletteMode theme.light;
  };
in
{
  nixos =
    { lib, ... }:
    {
      # No imports of inputs.noctalia.nixosModules here: v5 ships both an
      # upstream module and one in nixpkgs, and enabling both collides. The
      # home-manager module below is the one that owns the config.
      services.gnome.evolution-data-server.enable = lib.mkDefault true;
    };

  home =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # Region recorder, bound to the bar's record button and to keybinds in
      # hyprland.lua. Toggle: a second invocation SIGINTs the running
      # wl-screenrec (which finalizes the mp4) and exits; the first
      # invocation then continues with the clipboard/dragon-drop handoff.
      recordRegion = pkgs.writeShellApplication {
        name = "record-region";
        runtimeInputs = with pkgs; [
          wl-screenrec
          slurp
          wl-clipboard
          libnotify
          coreutils
          procps
          dragon-drop
          socat
          jq
          gawk
        ];
        text = ''
          pkill -INT -x wl-screenrec && exit 0

          outdir="''${HOME}/Videos/recordings"
          mkdir -p "$outdir"
          timestamp=$(date +%Y%m%d_%H%M%S)
          outfile="''${outdir}/recording_''${timestamp}.mp4"

          geometry=$(slurp) || { echo "Selection cancelled"; exit 1; }

          echo "Recording region: $geometry"
          echo "Output: $outfile"
          echo "Press Ctrl+C or run record-region again to stop."

          # Trap SIGINT so wl-screenrec exits cleanly and finalizes the mp4
          trap 'echo ""' INT
          wl-screenrec --geometry "$geometry" --filename "$outfile" || true
          trap - INT

          if [ -f "$outfile" ] && [ -s "$outfile" ]; then
            printf '%s' "$outfile" | wl-copy
            notify-send -i video-x-generic "Recording saved" "$outfile (path copied)"
            echo "Saved: $outfile"

            # Spawn dragon-drop for easy drag-and-drop of the recording
            dragon-drop --and-exit "$outfile" &
            DRAGON_PID=$!
            sleep 0.3

            # Background listener: reposition dragon-drop to bottom-right
            # of the focused monitor whenever the user switches monitors
            (
              set +e
              trap 'exit 0' TERM

              reposition() {
                mon=$(hyprctl -j monitors | jq -r '
                  [.[] | select(.focused)][0] |
                  "\(.x) \(.y) \(.width) \(.height) \(.scale)"')
                [ -n "$mon" ] || return 0
                read -r mx my mw mh ms <<< "$mon"

                win=$(hyprctl -j clients | jq -r '
                  [.[] | select(.class == "dragon-drop")][0] |
                  "\(.size[0]) \(.size[1])"')
                [ -n "$win" ] && [ "$win" != "null null" ] || return 0
                read -r ww wh <<< "$win"

                tx=$(awk "BEGIN { printf \"%d\", $mx + ($mw / $ms) - $ww - 20 }")
                ty=$(awk "BEGIN { printf \"%d\", $my + ($mh / $ms) - $wh - 20 }")
                hyprctl dispatch "hl.dsp.window.move({ window = \"class:dragon-drop\", x = $tx, y = $ty, relative = false })" \
                  >/dev/null 2>&1
                return 0
              }

              socat -U - \
                "UNIX-CONNECT:''${XDG_RUNTIME_DIR}/hypr/''${HYPRLAND_INSTANCE_SIGNATURE}/.socket2.sock" \
                2>/dev/null \
              | while IFS= read -r ev; do
                  case "$ev" in focusedmon*) reposition ;; esac
                done
            ) &
            FOLLOW_PID=$!

            wait $DRAGON_PID 2>/dev/null || true
            kill $FOLLOW_PID 2>/dev/null || true
          else
            notify-send -u critical "Recording failed" "No output file produced"
            exit 1
          fi
        '';
      };
    in
    {
      imports = [ inputs.noctalia.homeModules.default ];

      # Double-tap caps -> toggle the launcher. The `dbl` alias is consumed by
      # the keyLayers-generated kanata config (cap-<layer>), so this is the
      # canonical home for the noctalia caps keybind. v5's CLI is `msg
      # panel-toggle <id>`, replacing v4's `ipc call launcher toggle`.
      keyLayers.extraAliases = lib.mkIf config.keyLayers.enable ''
        launcher (cmd noctalia msg panel-toggle launcher)
        dbl (tap-dance-eager 250 (XX @launcher))
      '';

      home.packages = with pkgs; [
        hicolor-icon-theme
        papirus-icon-theme
        wl-clipboard
        grim
        slurp
        recordRegion
      ];

      services.cliphist.enable = true;

      # Fallback icon for the window widget when nothing is focused.
      xdg.dataFile."icons/hicolor/scalable/apps/user-desktop.svg".text = ''
        <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
          <rect x="3" y="4" width="18" height="16" rx="2" ry="2" />
          <line x1="3" y1="8" x2="21" y2="8" />
          <line x1="7" y1="6" x2="7.01" y2="6" />
          <line x1="11" y1="6" x2="11.01" y2="6" />
        </svg>
      '';

      # ws-peek: local Luau plugin, a transient bottom-centre strip of the active
      # workspace's windows. Local plugins are scanned from
      # $XDG_DATA_HOME/noctalia/plugins (plugin_source_paths.cpp), not
      # ~/.config. It is driven from outside -- plugins have no window or
      # workspace API -- by workspace-wallpaper-daemon in modules/hyprland.
      xdg.dataFile."noctalia/plugins/ws-peek".source = ./ws-peek;

      # Upstream's unit restarts on every config.toml change (X-Restart-Triggers)
      # and has the default KillMode=control-group, so a restart killed every
      # app the shell had spawned: launcher apps, `exec` actions, all of it
      # lives in noctalia.service's cgroup. Kill only the shell itself.
      systemd.user.services.noctalia.Service.KillMode = "process";

      programs.noctalia = {
        enable = lib.mkDefault true;

        customPalettes.base16 = base16Palette;

        # v5 manages its own user service. The v4 module hand-rolled one
        # because upstream's was unreliable; that is no longer true, and a
        # second unit would just fight it.
        systemd.enable = lib.mkDefault true;

        # Deliberately small. Anything not here is an upstream default, which
        # is the point of the rewrite. config.toml only seeds initial state --
        # settings.toml (unmanaged, in $XDG_STATE_HOME) layers on top and is
        # where the settings UI actually persists runtime changes, so this
        # isn't clobbered by using the in-app theme picker afterward.
        #
        # `bar.default` rather than `bars = [...]`: v5 keys bars by name in a
        # `[bar.<name>]` table (config_service.cpp reads `merged["bar"]` as a
        # table-of-tables), not an array -- verified by reading the TOML
        # loader directly, since v5's own schema validator treats `position`
        # as a special case emitted outside the normal field list.
        #
        # `end` replaces upstream's default list (config_types.h endWidgets)
        # wholesale, so it's that list plus `screenshot` and `record`.
        # Screenshot is noctalia's builtin (left = region, right = menu);
        # record is a custom_button driving record-region above.
        #
        # `start` is likewise upstream's list (startWidgets) plus `taskbar`,
        # limited to the active workspace: it orders windows by x then y, so
        # in this vertical bar it reads top-to-bottom as columns left-to-right.
        settings = {
          plugins.enabled = [ "niko/ws-peek" ];
          bar.default = {
            position = "left";
            start = [
              "launcher"
              "wallpaper"
              "workspaces"
              "taskbar"
            ];
            end = [
              "media"
              "tray"
              "notifications"
              "clipboard"
              "network"
              "bluetooth"
              "volume"
              "brightness"
              "battery"
              "screenshot"
              "record"
              "control-center"
              "session"
            ];
          };
          widget.taskbar = {
            type = "taskbar";
            only_active_workspace = true;
          };
          widget.record = {
            type = "custom_button";
            glyph = "player-record";
            tooltip = "Record region (click again to stop)";
            actions.left = "exec ${lib.getExe recordRegion}";
          };
          shell.screenshot.freeze_screen = true;
          # Launcher/taskbar/dock apps get their own app-<name>@<uuid>.service
          # (systemd-run) instead of living in noctalia.service's cgroup.
          shell.launch_apps_as_systemd_services = true;
          theme = {
            source = "custom";
            custom_palette = "base16";
          };
        };
      };
    };
}
