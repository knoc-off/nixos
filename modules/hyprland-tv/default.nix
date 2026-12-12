{
  self,
  ...
}:
{
  home =
    {
      config,
      lib,
      pkgs,
      upkgs,
      ...
    }:
    let
      system = pkgs.stdenv.hostPlatform.system;
      noctaliaCmd = lib.getExe config.programs.noctalia.package;

      mainMod = "SUPER";

      displayScale = 2;

      # Same self-contained plugin fragments as the laptop config. kinetic-scroll
      # is kept for the couch touchpad; scroll-overview is the primary "remote"
      # navigation surface.
      hyprPlugins = [
        (import ../hyprland/plugins/kinetic-scroll.nix { inherit pkgs upkgs lib; })
        (import ../hyprland/plugins/scroll-overview.nix {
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
        M.playerctl = "${lib.getExe pkgs.playerctl}"
        M.display_scale = ${toString displayScale}
        M.tv_remote = "${lib.getExe self.packages.${system}.tv-remote}"
        return M
      '';

      hyprctl = lib.getExe' config.wayland.windowManager.hyprland.package "hyprctl";

      # Noctalia plugin for the controller: the overview HUD and the ring menu.
      tvHud = pkgs.runCommand "tv-hud" { } ''
        cp -r ${./tv-hud} $out
        chmod -R u+w $out
        substituteInPlace $out/ring.luau $out/browser.luau \
          --replace-fail @tv_remote@ ${lib.getExe self.packages.${system}.tv-remote} \
          --replace-fail @hyprctl@ ${hyprctl}
        substituteInPlace $out/playing.luau \
          --replace-fail @tv_remote@ ${lib.getExe self.packages.${system}.tv-remote}
        substituteInPlace $out/clock.luau \
          --replace-fail @wpctl@ ${pkgs.wireplumber}/bin/wpctl
      '';

      # While scroll-overview is open (its "scrolloverview" submap is active):
      # the HUD's clock, player and selected window, plus ws-peek's minimap of
      # every workspace, as workspace-wallpaper-daemon shows it on the laptop.
      # Plugins have no window API, so this feeds them over plugin IPC.
      # Vibecoded (AI-written, reviewed only by testing it on the TV).
      tvHudDaemon = pkgs.writeShellScript "tv-hud-daemon" ''
        set -euo pipefail
        HYPRCTL=${hyprctl}
        JQ=${lib.getExe pkgs.jq}
        NOCTALIA=${noctaliaCmd}

        msg() {
          "$NOCTALIA" msg plugin "$@" >/dev/null 2>&1 || true
        }

        # The minimap and the selected window (= the focused one), redrawn on
        # every change while the overview is open.
        show() {
          local mon_json mon map
          mon_json=$("$HYPRCTL" -j monitors | "$JQ" -c 'map(select(.focused))[0] // empty') || return 0
          [ -n "$mon_json" ] || return 0
          mon=$("$JQ" -r .name <<<"$mon_json")
          map=$("$HYPRCTL" -j clients | "$JQ" -c -f ${../hyprland/ws-peek-layout.jq} \
            --arg mode map --argjson mon "$mon_json") || return 0
          if [ -n "$map" ]; then
            msg niko/ws-peek:map "$mon" show "$map"
          else
            msg niko/ws-peek:map all hide
          fi
          msg niko/tv-hud:window "$mon" show "$("$HYPRCTL" -j activewindow | "$JQ" -c '{ class, title }')"
        }

        hide() {
          msg niko/ws-peek:map all hide
          for entry in clock playing window; do
            msg "niko/tv-hud:$entry" all hide
          done
        }

        for _ in $(seq 30); do
          "$NOCTALIA" msg status >/dev/null 2>&1 && break
          sleep 1
        done

        open=0
        ${lib.getExe pkgs.socat} -U - "UNIX-CONNECT:$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock" | while IFS= read -r line; do
          case "$line" in
            submap\>\>scrolloverview)
              # The overview opened, or the ring menu closed back into it.
              if [ "$open" = 0 ]; then
                open=1
                msg niko/tv-hud:clock all show
                msg niko/tv-hud:playing all show
              fi
              show
              ;;
            submap\>\>tvmenu*)
              # The ring menu (hyprland.lua), over the overview or not.
              ;;
            submap\>\>*)
              if [ "$open" = 1 ]; then
                open=0
                hide
              fi
              ;;
            activewindowv2\>\>* | openwindow\>\>* | closewindow\>\>* | movewindowv2\>\>*)
              if [ "$open" = 1 ]; then
                show
              fi
              ;;
          esac
        done
      '';
    in
    {
      # Idle policy lives in modules/users/tv/power.nix, which owns hypridle.
      wayland.windowManager.hyprland = {
        enable = true;
        package = upkgs.hyprland;
        systemd.enable = false; # UWSM handles session/systemd integration

        # Enabling the module otherwise turns on home-manager's own xdg.portal
        # layer, which sets NIX_XDG_DESKTOP_PORTAL_DIR to the user profile and
        # so hides every portal declared at the system level -- including the
        # RemoteDesktop backend KDE Connect needs. Portals live in the NixOS
        # config (modules/users/tv.nix).
        portalPackage = null;

        configType = "lua";
      };

      xdg.configFile."hypr/hyprland.lua".source = ./hyprland.lua;
      xdg.configFile."hypr/nix-env.lua".source = nixEnvLua;
      xdg.configFile."hypr/plugins.lua".source = pluginsLua;

      # Local plugins are scanned from $XDG_DATA_HOME/noctalia/plugins.
      xdg.dataFile."noctalia/plugins/tv-hud".source = tvHud;
      programs.noctalia.settings.plugins.enabled = [ "niko/tv-hud" ];

      systemd.user.services.tv-hud-daemon = {
        Unit = {
          Description = "Steam Controller overview HUD for the TV";
          After = [
            "noctalia.service"
            "graphical-session.target"
          ];
          PartOf = [ "graphical-session.target" ];
          ConditionEnvironment = "HYPRLAND_INSTANCE_SIGNATURE";
        };
        Service = {
          ExecStart = "${tvHudDaemon}";
          # Also when Hyprland's socket closes under it.
          Restart = "always";
          RestartSec = 2;
        };
        Install.WantedBy = [ "graphical-session.target" ];
      };

      home.activation.seedHyprUserConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        target="$HOME/.config/hypr/user.lua"
        if [ ! -f "$target" ]; then
          install -Dm644 ${../hyprland/user-default.lua} "$target"
        fi
      '';
    };
}
