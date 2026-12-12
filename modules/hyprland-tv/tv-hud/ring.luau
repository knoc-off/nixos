-- Ring menu for the Steam Controller. Y opens it (hyprland-tv/hyprland.lua),
-- which also enters a Hyprland submap whose binds send these IPC events:
--   open <menu> | up | down | left | right | prev | next | select | close
-- Those binds leave the submap themselves; a click on an item has to leave it
-- from here (tv_menu_leave in hyprland.lua).
local parts = require("./parts.luau")

local TV_REMOTE, HYPRCTL = "@tv_remote@", "@hyprctl@"

local function dispatch(code)
	return { HYPRCTL, "dispatch", code }
end

local function toWorkspace(n)
	return {
		label = "To " .. n,
		glyph = "square-number-" .. n,
		-- follow = false: the overview stays where it is and shows the move.
		run = dispatch("hl.dsp.window.move({ workspace = " .. n .. ", follow = false })"),
	}
end

-- With windows tiled to fill the screen, fullscreen looks the same either way
-- but still matters (direct scanout, the idle inhibit rule, Firefox's
-- toolbars), so the item says which way it goes, read from the focused window
-- each time the window menu opens (onIpc).
local FULLSCREEN = {
	run = {
		HYPRCTL,
		"eval",
		-- Out of the overview first, onto the selected window.
		'hl.plugin.scrolloverview._dispatch("overview", "off") hl.dispatch(hl.dsp.window.fullscreen({ mode = "fullscreen", action = "toggle" }))',
	},
}
local function setFullscreen(on)
	FULLSCREEN.label = if on then "Exit fullscreen" else "Fullscreen"
	FULLSCREEN.glyph = if on then "minimize" else "maximize"
end
setFullscreen(false)

-- Items start at the top and go clockwise. `icon` is an app id for
-- noctalia.appIconPath, `glyph` a Tabler name. `alt` is the menu a back grip
-- flips to, for actions that should not be one stray press away.
local MENUS = {
	apps = {
		title = "Apps",
		alt = "more",
		items = {
			{ label = "Jellyfin", icon = "org.jellyfin.JellyfinDesktop", run = { TV_REMOTE, "app", "jellyfin" } },
			{ label = "Spotify", icon = "spotify", run = { TV_REMOTE, "app", "spotify" } },
			{ label = "Firefox", icon = "firefox", run = { TV_REMOTE, "app", "firefox" } },
			{ label = "mGBA", icon = "io.mgba.mGBA", run = dispatch('hl.dsp.exec_cmd("mgba-qt")') },
			{ label = "Search", glyph = "search", run = { TV_REMOTE, "launcher" } },
			{ label = "Wallpaper", glyph = "dice-5", run = { TV_REMOTE, "wallpaper" } },
			{ label = "Sleep", glyph = "zzz", run = { TV_REMOTE, "sleep" } },
		},
	},
	more = {
		title = "More",
		alt = "apps",
		items = {
			{ label = "Not this", glyph = "thumb-down", run = { TV_REMOTE, "wallpaper", "nope" } },
		},
	},
	-- For the overview's selected window, which is Hyprland's focused one.
	window = {
		title = "Window",
		items = {
			{ label = "Close", glyph = "x", run = { TV_REMOTE, "close" } },
			FULLSCREEN,
			toWorkspace(1),
			toWorkspace(2),
			toWorkspace(3),
		},
	},
}

-- The disc, the circle the item centres sit on, and an item; sized so the
-- centre text (230 x 160) clears the items for up to 8 of them.
local SIZE, RADIUS, ITEM = 620, 225, 132
local current, sel = nil, 1

-- The stick, from steam-controller-keymap (modules/users/tv): "x y", x right
-- and y up, each -1..1. Pushed past POINT, it points at an item by angle.
local STICK_FILE = "/run/steam-controller/stick"
local POINT = 0.5

local function stick()
	local x, y = (noctalia.readFile(STICK_FILE) or ""):match("^(%S+) (%S+)")
	return tonumber(x) or 0, tonumber(y) or 0
end

-- Item i of n, as an offset from the centre (screen y grows downward).
local function pos(i, n)
	local a = math.rad(-90 + (i - 1) * 360 / n)
	return math.cos(a) * RADIUS, math.sin(a) * RADIUS
end

-- Step to whichever ring neighbour lies further in the pressed direction, so
-- the arrows walk around the ring the way it looks.
local function move(dx, dy)
	local n = #current.items
	local x, y = pos(sel, n)
	local best, bestGain = sel, 0
	for _, j in ipairs({ sel % n + 1, (sel - 2) % n + 1 }) do
		local jx, jy = pos(j, n)
		local gain = (jx - x) * dx + (jy - y) * dy
		if gain > bestGain then
			best, bestGain = j, gain
		end
	end
	sel = best
end

local render

local function finish(byClick, run)
	current = nil
	layer.setNeedsFrameTick(false)
	render()
	if not byClick then
		if run then
			noctalia.runAsync(run)
		end
		return
	end
	-- Leave the submap before the action, which may change focus or the
	-- submap itself.
	noctalia.runAsync({ HYPRCTL, "eval", "tv_menu_leave()" }, function()
		if run then
			noctalia.runAsync(run)
		end
	end)
end

local function item(i, it)
	local selected = i == sel
	return {
		key = "item-" .. it.label,
		align = "center",
		justify = "center",
		gap = 6,
		radius = ITEM / 2,
		fill = if selected then "primary/0.3" else "surface_container_high",
		border = if selected then "primary" else "on_surface/0.15",
		borderWidth = if selected then 3 else 1,
		scale = if selected then 1.12 else 1,
		onClick = function()
			finish(true, it.run)
		end,
		onHover = function(state)
			if state == "true" and current and sel ~= i then
				sel = i
				render()
			end
		end,
	}, {
		if it.icon then parts.icon(it.icon, 56) else ui.glyph({ name = it.glyph, size = 56 }),
		ui.label({ text = it.label, fontSize = 17, maxWidth = ITEM - 16, maxLines = 2, textAlign = "center" }),
	}
end

function render()
	if not current then
		layer.render(parts.hidden())
		return
	end
	-- No absolute positioning: a row lays its children out left to right, so
	-- each is translated from where the row put it (`used`) to its place.
	local nodes, used = {}, 0
	local function place(make, props, children, cx, cy, w, h)
		props.width, props.height = w, h
		props.translateX = math.round(SIZE / 2 + cx - w / 2) - used
		props.translateY = math.round(SIZE / 2 + cy - h / 2)
		used += w
		table.insert(nodes, make(props, children))
	end
	place(ui.box, {
		key = "disc",
		radius = SIZE / 2,
		fill = "surface/0.94",
		border = "on_surface/0.12",
		borderWidth = 1,
	}, {}, 0, 0, SIZE, SIZE)
	local items = current.items
	for i, it in ipairs(items) do
		local props, children = item(i, it)
		local x, y = pos(i, #items)
		place(ui.column, props, children, x, y, ITEM, ITEM)
	end
	place(ui.column, { key = "centre", align = "center", justify = "center", gap = 8 }, {
		ui.label({ key = "title", text = current.title, fontSize = 18, color = "on_surface/0.6" }),
		ui.label({ key = "label", text = items[sel].label, fontSize = 30, fontWeight = "bold", maxWidth = 220, maxLines = 2, textAlign = "center" }),
		parts.hints({ { { "A" }, "Select" }, { { "B" }, "Close" } }),
	}, 0, 0, 230, 160)
	layer.render(ui.row({ key = "ring", width = SIZE, height = SIZE, align = "start", justify = "start" }, nodes))
end

local STEP = { up = { 0, -1 }, down = { 0, 1 }, left = { -1, 0 }, right = { 1, 0 } }

function onIpc(event, payload)
	if event == "open" then
		current, sel = MENUS[payload], 1
		layer.setNeedsFrameTick(current ~= nil)
		if current == MENUS.window then
			-- Shown as "Fullscreen" until hyprctl answers, a few ms later.
			setFullscreen(false)
			noctalia.runAsync({ HYPRCTL, "-j", "activewindow" }, function(result)
				local ok, win = pcall(noctalia.json.decode, result.stdout)
				-- fullscreen is a mode bitmask: 1 maximized, 2 fullscreen.
				setFullscreen(ok and type(win) == "table" and bit32.band(tonumber(win.fullscreen) or 0, 2) ~= 0)
				if current == MENUS.window then
					render()
				end
			end)
		end
		render()
	elseif not current then
		return
	elseif event == "select" then
		finish(false, current.items[sel].run)
	elseif event == "close" then
		finish(false)
	elseif event == "page" then
		if current.alt then
			current, sel = MENUS[current.alt], 1
			render()
		end
	elseif event == "next" then
		sel = sel % #current.items + 1
		render()
	elseif event == "prev" then
		sel = (sel - 2) % #current.items + 1
		render()
	elseif STEP[event] then
		-- The stick also sends arrows (steam-controller-keymap); while it is
		-- pushed, its angle already picks the item. The left pad still steps.
		local x, y = stick()
		if x * x + y * y < 0.3 * 0.3 then
			move(STEP[event][1], STEP[event][2])
			render()
		end
	end
end

-- Every frame while open: follow the stick's angle, and keep the last item
-- when it springs back to the centre.
function onFrameTick()
	if not current then
		return
	end
	local x, y = stick()
	if x * x + y * y < POINT * POINT then
		return
	end
	local n = #current.items
	-- Screen angle (y down), with item 1 at the top (-90) and the rest clockwise.
	local deg = math.deg(math.atan2(-y, x))
	local i = math.round((deg + 90) / (360 / n)) % n + 1
	if i ~= sel then
		sel = i
		render()
	end
end

render()
