# The Steam Controller as the TV remote, in its built-in mouse/keyboard mode.
# The right pad stays the mouse pointer; every button is mapped here, and the
# F-keys it sends are bound in hyprland-tv/hyprland.lua.
# Vibecoded (AI-written, reviewed only by testing it on the TV).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  steamControllerKeymap = pkgs.writers.writePython3Bin "steam-controller-keymap" {
    libraries = [ pkgs.python3Packages.evdev ];
    flakeIgnore = [
      "E501"
      "W503"
    ];
  } (builtins.readFile ./steam-controller.py);

  # Button and key/mouse names are listed in steam-controller.py. This is the
  # whole map: a button left out does nothing. Media keys are F-keys because
  # the firmware ignores its own media key codes.
  keymap = {
    A = "key:RETURN";
    B = "key:ESCAPE";
    RT = "mouse:LEFT";
    LT = "mouse:RIGHT"; # also "actions": the overview's window page, the browser's order
    RPAD_CLICK = "mouse:LEFT";
    # The stick is read by the service itself (deadzone, one arrow at a time).
    PAD_UP = "key:UP";
    PAD_DOWN = "key:DOWN";
    PAD_LEFT = "key:LEFT";
    PAD_RIGHT = "key:RIGHT";
    X = "key:F5"; # play/pause
    Y = "key:F4"; # ring menu
    LB = "key:F7"; # previous window
    RB = "key:F9"; # next window
    STEAM = "key:F10"; # overview
    BACK = "key:F6"; # volume down
    START = "key:F8"; # volume up
    STICK = "key:F12"; # mute
    LGRIP = "mouse:SCROLL_UP";
    RGRIP = "mouse:SCROLL_DOWN";
  };
in
{
  systemd.services.steam-controller-keymap = {
    description = "Steam Controller keymap for the TV remote";
    wantedBy = [ "multi-user.target" ];
    # systemctl: a controller connecting starts tv-wake.service.
    path = [ config.systemd.package ];
    serviceConfig = {
      ExecStart = lib.escapeShellArgs (
        [ (lib.getExe steamControllerKeymap) ] ++ lib.mapAttrsToList (button: target: "${button}=${target}") keymap
      );
      # /run/steam-controller/stick, read by the tv user's ring menu.
      RuntimeDirectory = "steam-controller";
      RuntimeDirectoryMode = "0755";
      # Also covers the dongle being unplugged or not there yet.
      Restart = "always";
      RestartSec = 2;
      # Exit 2 is a bad keymap: restarting would not fix it.
      RestartPreventExitStatus = 2;
    };
  };

  # The tv user's moonlight.service stops this for a stream and starts it
  # again after (modules/users/tv/default.nix).
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (subject.user == "tv" &&
          action.id == "org.freedesktop.systemd1.manage-units" &&
          action.lookup("unit") == "steam-controller-keymap.service" &&
          ["start", "stop"].indexOf(action.lookup("verb")) >= 0)
        return polkit.Result.YES;
    });
  '';
}
