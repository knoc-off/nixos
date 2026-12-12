-- TV config: fullscreen-looking scrolling tape, driven by a remote/touchpad.
-- Deliberately lean -- no event handlers, no polling timers, no custom layout
-- logic. If you need a one-off tweak on the box itself, put it in user.lua.
local env = require("nix-env")
local mainMod = "SUPER"

-- Plugins: kinetic-scroll (touchpad momentum) and scroll-overview (the primary
-- navigation surface). Generated from the Nix plugin modules.
require("plugins")

-- Single HDMI output, no fractional scaling. Explicit mode: the Hisense EDID
-- marks 4K30 as preferred, and highrr would take 800x600@60.32 over 4K@60.00.
-- refresh-rate.lua drops to the video's rate during playback.
hl.monitor({ output = "", mode = "3840x2160@60", position = "auto", scale = env.display_scale })

hl.config({
	ecosystem = {
		no_update_news = true,
	},

	-- Zero gaps/borders/rounding everywhere: on a TV, edge decoration is just
	-- wasted pixels behind the overscan.
	general = {
		layout = "scrolling",
		gaps_in = 0,
		gaps_out = 0,
		border_size = 0,
	},

	-- column_width maxes out at exactly 1.0, so every column fills the monitor.
	-- Windows therefore always *look* fullscreen while the tape still scrolls
	-- left/right, and nothing is ever partially off-screen.
	scrolling = {
		direction = "right",
		column_width = 1.0,
		fullscreen_on_one_column = true,
		focus_fit_method = 0, -- 0 = center, 1 = fit
		wrap_focus = true,
	},

	decoration = {
		rounding = 0,
		blur = {
			enabled = false,
		},
	},

	misc = {
		disable_hyprland_logo = true,
		force_default_wallpaper = 0,
		focus_on_activate = true,
		-- Any input wakes the panel, so SUPER+SHIFT+D is a fallback rather than
		-- the only way out of a DPMS-off state.
		mouse_move_enables_dpms = true,
		key_press_enables_dpms = true,
	},

	-- Let fullscreen video bypass compositing entirely. Meaningful power and
	-- quality win on this iGPU.
	render = {
		direct_scanout = 2, -- 0 = off, 1 = on, 2 = auto
	},

	-- Within this delay of the last wheel bind, Hyprland skips the binds and
	-- hands the scroll to the window (default 300 ms), so a quick second grip
	-- press scrolled the app under the ring. Only the ring's submaps bind the
	-- wheel, and a grip press is one click, so nothing needs the throttle.
	binds = {
		scroll_event_delay = 0,
	},

	cursor = {
		warp_on_change_workspace = true,
		inactive_timeout = 3,
		hide_on_key_press = true,
	},

	input = {
		-- See modules/hyprland/hyprland.lua for why: stops a stray Caps_Lock
		-- keysym (kanata startup race, wtype, VMs) from latching the XKB lock.
		kb_options = "caps:none",
		follow_mouse = 1,
		repeat_rate = 25,
		repeat_delay = 200,
		touchpad = {
			natural_scroll = true,
			tap_to_click = true,
			middle_button_emulation = true,
			scroll_factor = 0.25,
		},
	},

	gestures = {
		scrolling = {
			move_snap_to_grid = true,
			move_snap_cursor = true,
		},
	},

	animations = {
		enabled = true,
	},
})

-- Curves & animations
hl.curve("snap", { type = "bezier", points = { { 0.2, 1 }, { 0.3, 1 } } })
hl.curve("smooth", { type = "bezier", points = { { 0.25, 0.8 }, { 0.25, 1 } } })

hl.animation({ leaf = "global", enabled = true, speed = 2, bezier = "snap" })
hl.animation({ leaf = "windowsMove", enabled = true, speed = 6, bezier = "snap" })
hl.animation({ leaf = "workspaces", enabled = true, speed = 2, bezier = "snap", style = "slidevert" })

-- Gestures
hl.gesture({ fingers = 3, direction = "horizontal", action = "scroll_move", scale = 1.0 })
hl.gesture({ fingers = 3, direction = "vertical", action = "workspace" })

-- Dropdown terminal (Ghostty)
do
	local drop_class = "com.mitchellh.ghostty-hdrop"
	local drop_ws = "drop_ghostty"

	hl.window_rule({
		match = { class = drop_class },
		float = true,
		size = "monitor_w (monitor_h*0.5)",
		move = "0 0",
		no_max_size = true,
	})

	hl.workspace_rule({
		workspace = "special:" .. drop_ws,
		animation = "slidevert",
	})

	hl.bind(mainMod .. " + grave", function()
		local wins = hl.get_windows({ class = drop_class })
		if #wins == 0 then
			hl.exec_cmd("ghostty --class=" .. drop_class, {
				workspace = "special:" .. drop_ws,
			})
		else
			hl.dispatch(hl.dsp.workspace.toggle_special(drop_ws))
		end
	end)
end

-- App pinning. Only apps actually installed on this host; add more as needed.
-- window_rule uses RE2 FullMatch (whole-string, case-sensitive), and Spotify
-- runs under XWayland with WM_CLASS "Spotify" (capital S) rather than a native
-- app_id -- unlike everything else here, so it needs the explicit case-fold.
hl.window_rule({ match = { class = "firefox" }, workspace = "1" })
hl.window_rule({ match = { class = "(?i)spotify" }, workspace = "2" })
hl.window_rule({ match = { class = "org.jellyfin.JellyfinDesktop" }, workspace = "3" })
-- Loose match: the Qt window and SDL's stream window may not share an app_id.
hl.window_rule({ match = { class = "(?i).*moonlight.*" }, workspace = "4" })

-- Jellyfin is the one thing the session opens by itself, so the stack comes up
-- on it. Started by Hyprland rather than as a unit: the mpv it spawns needs
-- HYPRLAND_INSTANCE_SIGNATURE for refresh-rate.lua's hyprctl calls.
hl.on("hyprland.start", function()
	hl.exec_cmd("jellyfin-desktop --tv --fullscreen")
end)

-- sway-audio-idle-inhibit already covers audible playback; this covers a paused
-- or silent fullscreen video so the idle timeout doesn't end the session
-- mid-movie. Moonlight: gamepad input does not count as activity.
hl.window_rule({ match = { class = "mpv|firefox|org.jellyfin.JellyfinDesktop|(?i:.*moonlight.*)" }, idle_inhibit = "fullscreen" })

-- Keybinds
hl.bind(mainMod .. " + w", hl.dsp.window.close())
hl.bind(mainMod .. " + f", hl.dsp.window.fullscreen({ mode = "fullscreen", action = "toggle" }))
hl.bind(mainMod .. " + SHIFT + L", hl.dsp.exec_cmd(env.noctalia .. " ipc call lockScreen lock"))

-- Force displays back on. Recovery for a DPMS-off state where the screens are
-- black but the session is alive, and for the projector losing sync while the
-- output is on (off -> on re-syncs it). Locked so it fires even while displays
-- are off / session idle. Deferred via oneshot timers: binding DPMS directly
-- can cause undefined behavior, so dispatch it just after the handler returns.
local function resync()
	hl.timer(function()
		hl.dispatch(hl.dsp.dpms({ action = "disable" }))
	end, { timeout = 100, type = "oneshot" })
	hl.timer(function()
		hl.dispatch(hl.dsp.dpms({ action = "enable" }))
	end, { timeout = 2100, type = "oneshot" })
end
hl.bind(mainMod .. " + SHIFT + D", resync, { locked = true })

-- Navigation: left/right moves along the tape, up/down changes workspace. This
-- matches scroll-overview's vertical layout, so the mental model is identical
-- whether or not the overview is open. SUPER+up is missing on purpose: the
-- K400's F7 sends exactly that chord and is the re-sync key (see below), so
-- "workspace up" is SUPER+k only.
hl.bind(mainMod .. " + left", hl.dsp.focus({ direction = "l" }))
hl.bind(mainMod .. " + right", hl.dsp.focus({ direction = "r" }))
hl.bind(mainMod .. " + down", hl.dsp.focus({ workspace = "e+1" }))

hl.bind(mainMod .. " + h", hl.dsp.focus({ direction = "l" }))
hl.bind(mainMod .. " + l", hl.dsp.focus({ direction = "r" }))
hl.bind(mainMod .. " + k", hl.dsp.focus({ workspace = "e-1" }))
hl.bind(mainMod .. " + j", hl.dsp.focus({ workspace = "e+1" }))

-- Remote mode: bare F1-F3 (Fn held on the K400) jump straight to the pinned
-- workspaces.
for i = 1, 3 do
	hl.bind("F" .. i, hl.dsp.focus({ workspace = i }))
end

-- Steam Controller remote actions. Its keymap (modules/users/tv/
-- steam-controller.nix) sends these bare F-keys; its firmware has no usable
-- media keys, so play and volume are F-keys too. submap_universal: the open
-- overview and the ring menu run in their own submaps, which otherwise swallow
-- a bind and hand the key to the window.
hl.bind("F5", hl.dsp.exec_cmd(env.playerctl .. " play-pause"), { locked = true, submap_universal = true }) -- X
hl.bind(
	"F6",
	hl.dsp.exec_cmd(env.wpctl .. " set-volume @DEFAULT_AUDIO_SINK@ 5%-"),
	{ locked = true, repeating = true, submap_universal = true }
) -- Back
hl.bind(
	"F8",
	hl.dsp.exec_cmd(env.wpctl .. " set-volume @DEFAULT_AUDIO_SINK@ 5%+ -l 1.0"),
	{ locked = true, repeating = true, submap_universal = true }
) -- Start
hl.bind(
	"F12",
	hl.dsp.exec_cmd(env.wpctl .. " set-mute @DEFAULT_AUDIO_SINK@ toggle"),
	{ locked = true, submap_universal = true }
) -- stick click
hl.bind("F7", hl.dsp.exec_cmd(env.tv_remote .. " prev")) -- LB
hl.bind("F9", hl.dsp.exec_cmd(env.tv_remote .. " next")) -- RB

-- Ring menu (the tv-hud noctalia plugin, modules/hyprland-tv/tv-hud): Y opens
-- it on Apps, everywhere; LB/RB turn its pages. LT means "actions for what is
-- on screen": in the overview it opens the ring on the selected window's
-- page, in the wallpaper browser it changes the order. While the ring is
-- open, one of these submaps routes the controller to it; each names the
-- submap to return to. tvmenu-browser is the ring's wallpaper browser.
-- The open ring covers and dims the screen (tv-hud/ring.luau). A higher order
-- is drawn earlier among overlay layers (Renderer.cpp arrangeLayersForMonitor),
-- so the HUD's clock and player stay above the dim, bright and clickable.
hl.layer_rule({ match = { namespace = "noctalia-plugin:niko/tv-hud:ring" }, order = 1 })
local MENU_BACK = { tvmenu = "reset", ["tvmenu-overview"] = "scrolloverview", ["tvmenu-browser"] = "reset" }
local function menu_msg(event, arg)
	hl.exec_cmd(env.noctalia .. " msg plugin niko/tv-hud:ring focused " .. event .. (arg and " " .. arg or ""))
end
-- Global: the plugin opens the wallpaper browser over `hyprctl eval`, after
-- the ring item that asks for it has left the submap. The ring gets the
-- submap too: from the overview's, its items close the overview first.
function tv_menu_open(menu, submap)
	menu_msg("open", menu .. " " .. submap)
	hl.dispatch(hl.dsp.submap(submap))
end
-- Global: the plugin calls it over `hyprctl eval` after a click on an item.
-- A no-op outside the ring's submaps, so calling it twice is harmless.
function tv_menu_leave()
	local back = MENU_BACK[hl.get_current_submap()]
	if back then
		hl.dispatch(hl.dsp.submap(back))
	end
end
for submap in pairs(MENU_BACK) do
	hl.define_submap(submap, function()
		-- The back grips scroll (steam-controller.nix): the ring's next page,
		-- the browser's next screen. mouse:273 is LT.
		for key, event in pairs({
			up = "up",
			down = "down",
			left = "left",
			right = "right",
			F7 = "prev",
			F9 = "next",
			mouse_up = "page",
			mouse_down = "page",
			["mouse:273"] = "options",
		}) do
			hl.bind(key, function()
				menu_msg(event)
			end)
		end
		hl.bind("return", function() -- A
			menu_msg("select")
			tv_menu_leave()
		end)
		for _, key in ipairs({ "escape", "F4" }) do -- B, Y
			hl.bind(key, function()
				menu_msg("close")
				tv_menu_leave()
			end)
		end
	end)
end
hl.bind("F4", function() -- Y
	tv_menu_open("apps", "tvmenu")
end)

-- The overview's own submap is defined by scroll-overview (plugins.lua); these
-- add to it. hl.plugin.scrolloverview only exists on the reload after the
-- plugin has loaded, as there.
if hl.plugin.scrolloverview then
	local so = hl.plugin.scrolloverview
	hl.define_submap("scrolloverview", function()
		hl.bind("F7", so.navigate("left")) -- LB
		hl.bind("F9", so.navigate("right")) -- RB
		hl.bind("F4", function() -- Y
			tv_menu_open("apps", "tvmenu-overview")
		end)
		-- LT. A bare click does nothing in this submap (plugins.lua).
		hl.bind("mouse:273", function()
			tv_menu_open("window", "tvmenu-overview")
		end)
	end)
end

-- Slideshow: the wallpaper alone on an empty workspace, a new frame every few
-- minutes (tv-wallpaper-slideshow.timer, modules/users/tv/wallpaper.nix),
-- until a key or a click. The idle timeout (modules/users/tv/power.nix) and
-- the ring start it.
local SLIDESHOW = "slideshow"
local function slideshow_end()
	if hl.get_current_submap() == SLIDESHOW then
		hl.dispatch(hl.dsp.submap("reset"))
		hl.exec_cmd("systemctl --user stop tv-wallpaper-slideshow.timer")
	end
end
local function slideshow_leave()
	if hl.get_current_submap() == SLIDESHOW then
		slideshow_end()
		hl.dispatch(hl.dsp.focus({ workspace = "previous" }))
	end
end
-- Global: `tv-remote slideshow [auto]` calls it over `hyprctl eval`. auto is
-- the idle timeout, which ignores inhibitors so that music does not hold it
-- off; a fullscreen video, an open menu or the overview still do.
function tv_slideshow(auto)
	local submap = hl.get_current_submap()
	if submap == SLIDESHOW or (auto and submap ~= "") then
		return
	end
	local win = auto and hl.get_active_window()
	-- fullscreen is a mode bitmask: 1 maximized, 2 fullscreen.
	if win and ((win.fullscreen or 0) & 2) ~= 0 then
		local class = win.class:lower()
		if class == "mpv" or class == "firefox" or class:find("moonlight", 1, true) then
			return
		end
	end
	hl.dispatch(hl.dsp.focus({ workspace = "name:" .. SLIDESHOW }))
	hl.dispatch(hl.dsp.submap(SLIDESHOW))
	hl.exec_cmd("systemctl --user start tv-wallpaper-slideshow.timer")
end
hl.define_submap(SLIDESHOW, function()
	-- Every key, button and click that no universal bind (play, volume, Steam)
	-- takes: swallowed, and back to where the slideshow started. Pointer
	-- motion alone cannot end it, Lua has no hook for it.
	hl.bind("catchall", slideshow_leave, { ignore_mods = true })
end)
-- Also when something else changes the workspace: the phone, the overview.
hl.on("workspace.active", function(ws)
	if not ws or ws.name ~= SLIDESHOW then
		slideshow_end()
	end
end)

hl.bind("F10", function() -- Steam
	-- An open ring goes first: the overview would remember its submap and
	-- return to it on close, without the ring. The slideshow's too.
	if MENU_BACK[hl.get_current_submap()] then
		menu_msg("close")
		tv_menu_leave()
	end
	slideshow_leave()
	hl.plugin.scrolloverview.overview("toggle all")
end, { submap_universal = true })

-- The K400's top row without Fn. It sends media keysyms and fixed chords, not
-- F-keys, so these are bound to what the keyboard actually emits:
--   F1 XF86Back      left to the app (browser back)
--   F2 XF86HomePage  whatever is playing audio, else Jellyfin
--   F3 ALT+Tab       overview. The plugin consumes bare arrows and Return
--                    itself while it's open, so no submap is needed here.
--   F4 Menu          launcher
--   F5 XF86Search    launcher
--   F6 SUPER+d       unbound
--   F7 SUPER+up      re-sync the projector
--   F8 SUPER+p       unbound
--   F9 XF86Tools     whatever is playing audio, else Spotify
--   F10-F12          media keys, below
--   Ins              KEY_SLEEP: toggles the whole stack, handled outside the
--                    session by actkbd (modules/users/tv/power.nix)
hl.bind("XF86HomePage", hl.dsp.exec_cmd(env.tv_remote .. " playing jellyfin"))
hl.bind("XF86Tools", hl.dsp.exec_cmd(env.tv_remote .. " playing spotify"))
hl.bind("ALT + Tab", function()
	hl.plugin.scrolloverview.overview("toggle all")
end)
hl.bind("Menu", hl.dsp.exec_cmd(env.tv_remote .. " launcher"))
hl.bind("XF86Search", hl.dsp.exec_cmd(env.tv_remote .. " launcher"))
hl.bind(mainMod .. " + up", resync, { locked = true })

-- Workspaces
for i = 1, 9 do
	hl.bind(mainMod .. " + " .. i, hl.dsp.focus({ workspace = i }))
	hl.bind(mainMod .. " + SHIFT + " .. i, hl.dsp.window.move({ workspace = i }))
end

-- Media keys (locked + repeating)
hl.bind(
	"XF86AudioRaiseVolume",
	hl.dsp.exec_cmd(env.wpctl .. " set-volume @DEFAULT_AUDIO_SINK@ 5%+ -l 1.0"),
	{ locked = true, repeating = true }
)
hl.bind(
	"XF86AudioLowerVolume",
	hl.dsp.exec_cmd(env.wpctl .. " set-volume @DEFAULT_AUDIO_SINK@ 5%-"),
	{ locked = true, repeating = true }
)

-- Dialogue boost on/off (louder center channel for 5.1; tv-dialog is from the
-- optiplex system config).
hl.bind(mainMod .. " + a", hl.dsp.exec_cmd("tv-dialog"))

-- Media keys (locked only)
hl.bind("XF86AudioMute", hl.dsp.exec_cmd(env.wpctl .. " set-mute @DEFAULT_AUDIO_SINK@ toggle"), { locked = true })
hl.bind("XF86AudioNext", hl.dsp.exec_cmd(env.playerctl .. " next"), { locked = true })
hl.bind("XF86AudioPrev", hl.dsp.exec_cmd(env.playerctl .. " previous"), { locked = true })
hl.bind("XF86AudioPlay", hl.dsp.exec_cmd(env.playerctl .. " play-pause"), { locked = true })
hl.bind("XF86AudioPause", hl.dsp.exec_cmd(env.playerctl .. " play-pause"), { locked = true })

-- Mouse binds
hl.bind(mainMod .. " + mouse:272", hl.dsp.window.drag(), { mouse = true })
hl.bind(mainMod .. " + mouse:273", hl.dsp.window.resize(), { mouse = true })

-- Source mutable user overrides
pcall(require, "user")

-- kanata per-window layer switching, generated by modules/keylayers when
-- keyLayers.enable = true; absent (and silently skipped) otherwise.
pcall(require, "kanata-app-layers")
