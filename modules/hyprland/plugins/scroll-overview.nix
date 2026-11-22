{
  pkgs,
  upkgs,
  lib,
  mainMod ? "SUPER",
  ...
}:
let
  # Third-party hypr plugins track Hyprland HEAD, not releases, so they need
  # the newest hyprland available -- against stable's 0.55.4 this fails to
  # compile on moved headers (hyprland/src/output/Monitor.hpp) and a changed
  # CHyprColor signature. upkgs carries 0.56.2, which it builds against.
  inherit (upkgs) hyprlandPlugins;

  package = hyprlandPlugins.mkHyprlandPlugin (finalAttrs: {
    pluginName = "scrolloverview";
    version = "0.1-unstable-2026-11-01";

    src = pkgs.fetchFromGitHub {
      owner = "yayuuu";
      repo = "hyprland-scroll-overview";
      rev = "a8dcca6fe3ddc2164774cb6925bc67c0b974a78f";
      hash = "sha256-684XIZXg/MPkFClgTJGUAVB/bEc4C2aTdD/nfQEt81o=";
    };

    # The version header is generated from git at build time; the sandboxed
    # fetchFromGitHub source has no .git, so pin the version explicitly to avoid
    # an "unknown" fallback.
    env.SCROLLOVERVIEW_BUILD_VERSION = "a8dcca6fe3dd";

    nativeBuildInputs = with pkgs; [ cmake ];

    buildInputs = with pkgs; [
      pango
      cairo
      lua5_4
    ];

    meta = {
      homepage = "https://github.com/yayuuu/hyprland-scroll-overview";
      description = "Scrollable overview plugin for Hyprland";
      license = lib.licenses.bsd3;
      platforms = lib.platforms.linux;
    };
  });
in
{
  inherit package;

  lua = ''
    hl.plugin.load("${package}/lib/libscrolloverview.so")

    hl.config({
      plugin = {
        scrolloverview = {
          gesture_distance = 300,
          scale = 0.5,
          workspace_gap = 100,
          input = {
            touchpad_scroll_factor = 7,
          },
        },
      },
    })

    -- hl.plugin.load() is deferred: the scrolloverview namespace does not exist
    -- during the first config pass, so calling it unguarded throws and aborts
    -- the eval before Hyprland loads the plugin. Guard it so the pass completes;
    -- the gesture registers on the post-load reload once the namespace exists.
    if hl.plugin.scrolloverview then
      local so = hl.plugin.scrolloverview
      so.gesture({ fingers = 4, direction = "up" })

      -- The plugin enters this submap on open and leaves it on close; that
      -- submap event is the only open/close signal it gives, and the ws-peek
      -- minimap (workspace-wallpaper-daemon) follows it. Defining it replaces
      -- the built-in keys, so they are re-declared here (upstream
      -- docs/wiki/Keybind-submap.md), plus hjkl.
      hl.define_submap("scrolloverview", function()
        for key, dir in pairs({
          left = "left", right = "right", up = "up", down = "down",
          h = "left", l = "right", k = "up", j = "down",
        }) do
          hl.bind(key, so.navigate(dir))
        end
        hl.bind("return", so.overview("off"))
        hl.bind("KP_Enter", so.overview("off"))
        hl.bind("escape", so.overview("off"))
        -- With the submap active an unbound click does nothing; this is the
        -- plugin's default click action.
        hl.bind("mouse:272", function()
          so.overview("select")
          so.window("select")
          so.overview("off")
        end, { mouse = true })
      end)
    end

    hl.bind("${mainMod} + TAB", function()
      hl.plugin.scrolloverview.overview("toggle")
    end, { submap_universal = true })
  '';
}
