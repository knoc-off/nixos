# Actions exposed as KDE Connect run-commands. They arrive via `/bin/sh -c`
# from kdeconnectd, so keeping the logic here rather than in the command string
# avoids nesting lua inside shell inside JSON inside a QSettings ini value.
{
  lib,
  writeShellApplication,
  coreutils,
  findutils,
  hyprland,
  jq,
  pipewire,
  procps,
  systemd,
}:
writeShellApplication {
  name = "tv-remote";

  runtimeInputs = [
    coreutils
    findutils
    hyprland
    jq
    pipewire
    procps
    systemd
  ];

  text = ''
    # kdeconnectd's unit pins PATH but inherits the rest of the session
    # environment, which is normally enough. Rediscover the socket anyway so
    # the command still works when run from ssh or a bare shell.
    if [ -z "''${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
      runtime="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
      if [ -d "$runtime/hypr" ]; then
        readarray -t instances < <(
          find "$runtime/hypr" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' | sort -rn
        )
        if [ "''${#instances[@]}" -gt 0 ]; then
          HYPRLAND_INSTANCE_SIGNATURE="''${instances[0]#* }"
          export HYPRLAND_INSTANCE_SIGNATURE
        fi
      fi
    fi

    dispatch() {
      hyprctl dispatch "$1" >/dev/null
    }

    # Match case-insensitively: XWayland clients report a capitalised WM_CLASS
    # (Spotify), while native wayland clients report a lowercase app_id.
    running() {
      hyprctl -j clients | jq -e --arg c "$1" \
        '[.[] | select(.class | test($c; "i"))] | length > 0' >/dev/null
    }

    usage() {
      cat <<'EOF'
    usage: tv-remote <command>

      ws N        focus workspace N
      next|prev   focus the next/previous window along the tape
      close       close the focused window
      launcher    toggle the noctalia launcher
      app NAME    focus NAME if running, else start it (firefox, spotify, jellyfin)
      playing [NAME]  focus the window that is playing audio, else app NAME
      sleep       stop the whole TV stack (the Ins key brings it back)
      wallpaper   roll a new wallpaper (tv-wallpaper.service)
      wallpaper nope  ban this one and its look-alikes, then roll
    EOF
    }

    case "''${1:-}" in
      ws)
        [ -n "''${2:-}" ] || { echo "tv-remote: ws needs a workspace" >&2; exit 1; }
        dispatch "hl.dsp.focus({ workspace = \"$2\" })"
        ;;
      next) dispatch 'hl.dsp.focus({ direction = "r" })' ;;
      prev) dispatch 'hl.dsp.focus({ direction = "l" })' ;;
      close) dispatch 'hl.dsp.window.close()' ;;
      # From $PATH deliberately: this must hit the noctalia instance actually
      # running in the session, not a separately built one.
      launcher) noctalia msg panel-toggle launcher ;;
      playing)
        # A running PipeWire output stream names its client's pid, which is
        # often a helper process; walk up until a window owns it.
        clients="$(hyprctl -j clients)"
        for pid in $(pw-dump | jq -r '.[]
          | select(.info.props["media.class"] == "Stream/Output/Audio" and .info.state == "running")
          | .info.props["application.process.id"] // empty'); do
          while [ "''${pid:-0}" -gt 1 ]; do
            if jq -e --argjson p "$pid" 'any(.[]; .pid == $p)' <<<"$clients" >/dev/null; then
              dispatch "hl.dsp.focus({ window = \"pid:$pid\" })"
              exit 0
            fi
            pid="$(ps -o ppid= -p "$pid" | tr -d ' ')" || break
          done
        done
        if [ -n "''${2:-}" ]; then exec "$0" app "$2"; fi
        ;;
      app)
        case "''${2:-}" in
          firefox)
            if running firefox; then
              dispatch 'hl.dsp.focus({ window = "class:firefox" })'
            else
              dispatch 'hl.dsp.exec_cmd("firefox")'
            fi
            ;;
          spotify)
            if running spotify; then
              dispatch 'hl.dsp.focus({ window = "class:(?i)spotify" })'
            else
              # Started as a unit so it lands in its own cgroup with a stable
              # name.
              systemctl --user start spotify.service
            fi
            ;;
          jellyfin)
            if running jellyfin; then
              dispatch 'hl.dsp.focus({ window = "class:(?i)jellyfin" })'
            else
              dispatch 'hl.dsp.exec_cmd("jellyfin-desktop --tv --fullscreen")'
            fi
            ;;
          *) echo "tv-remote: unknown app ''${2:-}" >&2; exit 1 ;;
        esac
        ;;
      sleep)
        # The same unit the idle timeout and the Ins key end up in. It kills
        # this session, caller included, hence --no-block.
        systemctl start --no-block tv-off.service
        ;;
      # A frame takes a few seconds; the unit (modules/users/tv/wallpaper.nix)
      # also makes a second press during a roll a no-op.
      wallpaper)
        case "''${2:-}" in
          "") systemctl --user start --no-block tv-wallpaper.service ;;
          nope) systemctl --user start --no-block tv-wallpaper-nope.service ;;
          *) echo "tv-remote: unknown wallpaper command $2" >&2; exit 1 ;;
        esac
        ;;
      -h | --help | "") usage ;;
      *) echo "tv-remote: unknown command $1" >&2; usage >&2; exit 1 ;;
    esac
  '';

  meta = {
    description = "Session actions for the TV, driven from a phone over KDE Connect";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "tv-remote";
  };
}
