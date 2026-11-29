# Power policy for the TV box.
#
# The tv stack is either fully up (greetd running, tv logged into Hyprland) or
# fully gone: no compositor, no KDE Connect, no Spotify -- nothing left for a
# phone to find. There is no half-asleep state in between.
#
# The box is also a server, so it never suspends, and the tv account cannot
# touch the machine's power state at all. The only thing it may do is end its
# own stack.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  user = "tv";
  systemctl = "${config.systemd.package}/bin/systemctl";

  tvStack = pkgs.writeShellApplication {
    name = "tv-stack";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      connected() {
        grep -qx connected /sys/class/drm/card*-*/status
      }

      on() {
        systemctl start greetd.service
      }

      off() {
        systemctl stop greetd.service
        # Whatever outlived the session (a tty login, an ssh shell).
        loginctl terminate-user ${user} 2>/dev/null || true
        # With the compositor gone the kernel console owns the output and
        # would keep the projector lit; power the link down instead.
        for blank in /sys/class/graphics/fb*/blank; do
          echo 4 >"$blank" 2>/dev/null || true
        done
      }

      case "''${1:-}" in
        off) off ;;
        toggle)
          if systemctl -q is-active greetd.service; then off; else on; fi
          ;;
        hotplug)
          if connected; then
            on
          else
            # A mode switch or re-sync must not look like "projector gone".
            sleep 20
            connected || off
          fi
          ;;
        *)
          echo "usage: tv-stack off|toggle|hotplug" >&2
          exit 1
          ;;
      esac
    '';
  };
in
{
  # The session never starts by itself, only from the Ins key or a display
  # being plugged in. graphical.target pulled it in on every boot and every
  # deploy, twice over: the greetd module's wantedBy, and upstream's
  # Wants=display-manager.service, which the module aliases to greetd. With
  # no display attached it then burned ~20 W (spotify and Hyprland spinning)
  # until hypridle fired.
  # TODO: check for a display at boot too, once the CEC adapter is wired.
  #
  # One oneshot per trigger. Starting a oneshot that is still running is a
  # no-op, which is what debounces a double key press or a burst of hotplug
  # events.
  systemd.services = {
    greetd = {
      wantedBy = lib.mkForce [ ];
      aliases = lib.mkForce [ ];
    };
  }
  //
    lib.mapAttrs'
      (
        verb: description:
        lib.nameValuePair "tv-${verb}" {
          inherit description;
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${lib.getExe tvStack} ${verb}";
          };
        }
      )
      {
        off = "Stop the whole TV stack";
        toggle = "Toggle the TV stack";
        hotplug = "Follow the projector's hotplug state";
      };

  # The K400's Ins/"PC sleep" key (KEY_SLEEP). Handled by a root daemon rather
  # than a Hyprland bind so it also works when there is no session to bind in.
  services.actkbd = {
    enable = true;
    bindings = [
      {
        keys = [ 142 ];
        events = [ "key" ];
        command = "${systemctl} start --no-block tv-toggle.service";
      }
    ];
  };

  # Projector powered off -> stack off, powered on -> stack on. Its quick
  # standby keeps hotplug asserted, so this only sees a real power-off (or a
  # deep sleep, if the projector has one).
  services.udev.extraRules = ''
    ACTION=="change", SUBSYSTEM=="drm", ENV{HOTPLUG}=="1", RUN+="${systemctl} start --no-block tv-hotplug.service"
  '';

  services.logind.settings.Login = {
    HandleSuspendKey = "ignore";
    HandleHibernateKey = "ignore";
  };

  systemd.sleep.settings.Sleep = {
    AllowSuspend = "no";
    AllowHibernation = "no";
    AllowHybridSleep = "no";
    AllowSuspendThenHibernate = "no";
  };

  # An active local session may power off and reboot without a password by
  # default, so removing sudo alone would not be enough.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (subject.user != "${user}") return;
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          action.lookup("unit") == "tv-off.service" &&
          action.lookup("verb") == "start")
        return polkit.Result.YES;
      if (/^org\.freedesktop\.login1\.(power-off|reboot|halt|suspend|hibernate|set-reboot)/.test(action.id))
        return polkit.Result.NO;
    });
  '';

  # Nobody at the keyboard and nothing audible (sway-audio-idle-inhibit) or
  # fullscreen (the idle_inhibit window rule) for 40 minutes: same off state
  # as the Ins key.
  home-manager.users.${user}.services.hypridle = {
    enable = true;
    settings.listener = [
      {
        timeout = 2400;
        on-timeout = "${systemctl} start --no-block tv-off.service";
      }
    ];
  };
}
