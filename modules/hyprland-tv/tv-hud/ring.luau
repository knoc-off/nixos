-- Ring menu for the Steam Controller: one ring of pages, LB/RB between them
-- (the tab strip under the disc). Y always opens it on Apps; LT in the
-- overview opens it on Window, for the selected window. Both binds live in
-- hyprland-tv/hyprland.lua, which also enters a Hyprland submap whose binds
-- send these IPC events:
--   open <page> <submap> | up | down | left | right | prev | next | page |
--   options | select | close
-- Those binds leave the submap themselves; a click on an item has to leave it
-- from here (tv_menu_leave in hyprland.lua).
local parts = require("./parts.luau")
local browser = require("./browser.luau")

local TV_REMOTE, HYPRCTL = "@tv_remote@", "@hyprctl@"

local function dispatch(code)
	return { HYPRCTL, "dispatch", code }
end

local OVERVIEW_OFF = { HYPRCTL, "eval", 'hl.plugin.scrolloverview._dispatch("overview", "off")' }

local function toWorkspace(n)
	return {
		label = "To " .. n,
		glyph = "square-number-" .. n,
		-- In the overview the window goes alone and the overview shows the
		-- move; anywhere else the view follows, or the window would just
		-- vanish. Runs after the ring's submap is gone, so this sees the
		-- overview's.
		run = {
			HYPRCTL,
			"eval",
			"hl.dispatch(hl.dsp.window.move({ workspace = "
				.. n
				.. ', follow = hl.get_current_submap() ~= "scrolloverview" }))',
		},
	}
end

-- With windows tiled to fill the screen, fullscreen looks the same either way
-- but still matters (direct scanout, the idle inhibit rule, Firefox's
-- toolbars), so the item says which way it goes, read from the focused window
-- each time the window page comes up (enter).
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

-- Items start at the top and go clockwise; the first is selected on open, so
-- it is the most likely pick and never a destructive one. With 4 or 8 items
-- the stick's four directions land exactly on items: the 4-item pages are a
-- d-pad, and on Apps Sleep sits at the bottom, opposite Jellyfin. `icon` is an
-- app id for noctalia.appIconPath, `glyph` a Tabler name, `danger` turns the
-- selection red.
local MENUS = {
	-- For the focused window, which in the overview is the selected one. The
	-- only page whose items act inside the overview; the others close it first.
	window = {
		title = "Window",
		items = {
			FULLSCREEN,
			toWorkspace(1),
			toWorkspace(2),
			toWorkspace(3),
			{ label = "Close", glyph = "x", danger = true, run = { TV_REMOTE, "close" } },
		},
	},
	apps = {
		title = "Apps",
		items = {
			{ label = "Jellyfin", icon = "org.jellyfin.JellyfinDesktop", run = { TV_REMOTE, "app", "jellyfin" } },
			{ label = "Spotify", icon = "spotify", run = { TV_REMOTE, "app", "spotify" } },
			{ label = "Firefox", icon = "firefox", run = { TV_REMOTE, "app", "firefox" } },
			{ label = "Moonlight", icon = "com.moonlight_stream.Moonlight", run = { TV_REMOTE, "app", "moonlight" } },
			{ label = "Sleep", glyph = "zzz", danger = true, run = { TV_REMOTE, "sleep" } },
			{ label = "mGBA", icon = "io.mgba.mGBA", run = dispatch('hl.dsp.exec_cmd("mgba-qt")') },
			{ label = "Search", glyph = "search", run = { TV_REMOTE, "launcher" } },
			-- Also on the Wallpaper page; here as the one-press roll it always was.
			{ label = "Wallpaper", glyph = "dice-5", run = { TV_REMOTE, "wallpaper" } },
		},
	},
	media = {
		title = "Playing",
		items = {
			{ label = "Play / pause", glyph = "player-play", run = { TV_REMOTE, "media", "play" } },
			{ label = "Next", glyph = "player-track-next", run = { TV_REMOTE, "media", "next" } },
			-- tv-dialog is from the optiplex system config, on the session's PATH.
			{ label = "Dialogue boost", glyph = "speakerphone", run = dispatch('hl.dsp.exec_cmd("tv-dialog")') },
			{ label = "Previous", glyph = "player-track-prev", run = { TV_REMOTE, "media", "prev" } },
		},
	},
	wallpaper = {
		title = "Wallpaper",
		items = {
			{ label = "New", glyph = "dice-5", run = { TV_REMOTE, "wallpaper" } },
			{ label = "Not this", glyph = "thumb-down", run = { TV_REMOTE, "wallpaper", "nope" } },
			{ label = "Slideshow", glyph = "slideshow", run = { TV_REMOTE, "slideshow" } },
			-- Reopens the submap the item just left, for browser.luau.
			{ label = "Browse", glyph = "photo", run = { HYPRCTL, "eval", 'tv_menu_open("wallpapers", "tvmenu-browser")' } },
		},
	},
}
-- LB/RB order, wrapping. Apps is the home page; Window is one press left of
-- it, so "Y, LB, A" is fullscreen for whatever is on screen.
local PAGES = { "window", "apps", "media", "wallpaper" }

-- The disc, the circle the item centres sit on, and an item; sized so the
-- centre text (230 x 160) clears the items for up to 8 of them.
local SIZE, RADIUS, ITEM = 620, 225, 132
-- Open and page-change animation, in ms, and how far a page slides in.
local ANIM, SLIDE = 160, 48

local page, current, sel = nil, nil, 1
local fromOverview = false
-- Focused window's title, for the Window page's centre.
local windowTitle = nil
-- ms since open / since the page changed, and the side the page came from.
local openT, pageT, pageDir = ANIM, ANIM, 0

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

local function ease(t)
	return 1 - (1 - math.min(t / ANIM, 1)) ^ 3
end

local render

-- Shows a page; dir is the side it slides in from (-1 left, 1 right, 0 none).
local function enter(name, dir)
	page, current, sel = name, MENUS[name], 1
	pageT, pageDir = if dir == 0 then ANIM else 0, dir
	if name ~= "window" then
		return
	end
	-- Shown as "Fullscreen" until hyprctl answers, a few ms later.
	setFullscreen(false)
	windowTitle = nil
	noctalia.runAsync({ HYPRCTL, "-j", "activewindow" }, function(result)
		local ok, win = pcall(noctalia.json.decode, result.stdout)
		win = if ok and type(win) == "table" then win else {}
		-- fullscreen is a mode bitmask: 1 maximized, 2 fullscreen.
		setFullscreen(bit32.band(tonumber(win.fullscreen) or 0, 2) ~= 0)
		windowTitle = if type(win.title) == "string" and win.title ~= "" then win.title else win.class
		if page == "window" and current then
			render()
		end
	end)
end

-- Runs the commands one after another.
local function chain(cmds, i)
	i = i or 1
	if cmds[i] then
		noctalia.runAsync(cmds[i], function()
			chain(cmds, i + 1)
		end)
	end
end

local function finish(byClick, run)
	local cmds = {}
	-- Leave the submap before the action, which may change focus or the
	-- submap itself.
	if byClick then
		table.insert(cmds, { HYPRCTL, "eval", "tv_menu_leave()" })
	end
	if run and fromOverview and page ~= "window" then
		table.insert(cmds, OVERVIEW_OFF)
	end
	if run then
		table.insert(cmds, run)
	end
	current = nil
	layer.setNeedsFrameTick(false)
	render()
	chain(cmds)
end

local function item(i, it)
	local selected = i == sel
	local accent = if it.danger then "error" else "primary"
	return {
		key = "item-" .. it.label,
		align = "center",
		justify = "center",
		gap = 6,
		radius = ITEM / 2,
		fill = if selected then accent .. "/0.3" else "surface_container_high",
		border = if selected then accent else "on_surface/0.15",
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

-- "[LB] Window  Apps  Playing  Wallpaper [RB]", the current page lit.
local function tabs()
	local nodes = { parts.button("LB") }
	for _, name in ipairs(PAGES) do
		local on = name == page
		table.insert(nodes, ui.label({
			key = "tab-" .. name,
			text = MENUS[name].title,
			fontSize = 20,
			fontWeight = if on then "bold" else nil,
			color = if on then "primary" else "on_surface/0.55",
		}))
	end
	table.insert(nodes, parts.button("RB"))
	return ui.row({
		key = "tabs",
		gap = 22,
		align = "center",
		justify = "center",
		paddingH = 14,
		paddingV = 10,
		radius = 26,
		fill = "surface/0.94",
		border = "on_surface/0.12",
		borderWidth = 1,
	}, nodes)
end

function render()
	if not current then
		layer.render(parts.hidden())
		return
	end
	local shown, slid = ease(openT), ease(pageT)
	local slide = pageDir * SLIDE * (1 - slid)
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
		props.opacity = slid
		local x, y = pos(i, #items)
		place(ui.column, props, children, x + slide, y, ITEM, ITEM)
	end
	place(ui.column, { key = "centre", align = "center", justify = "center", gap = 8, opacity = slid }, {
		ui.label({
			key = "title",
			text = if page == "window" and windowTitle then windowTitle else current.title,
			fontSize = 18,
			color = "on_surface/0.6",
			maxWidth = 220,
			maxLines = 1,
		}),
		ui.label({ key = "label", text = items[sel].label, fontSize = 30, fontWeight = "bold", maxWidth = 220, maxLines = 2, textAlign = "center" }),
		parts.hints({ { { "A" }, "Select" }, { { "B" }, "Close" } }),
	}, slide, 0, 230, 160)
	layer.render(ui.column({ key = "menu", gap = 20, align = "center", opacity = shown, scale = 0.94 + 0.06 * shown }, {
		ui.row({ key = "ring", width = SIZE, height = SIZE, align = "start", justify = "start" }, nodes),
		tabs(),
	}))
end

local STEP = { up = { 0, -1 }, down = { 0, 1 }, left = { -1, 0 }, right = { 1, 0 } }

local function turn(dir)
	local i = table.find(PAGES, page) or 1
	enter(PAGES[(i - 1 + dir) % #PAGES + 1], dir)
	render()
end

function onIpc(event, payload)
	local name, submap = (payload or ""):match("^(%S*)%s*(%S*)")
	if event == "open" and name == "wallpapers" then
		browser.open()
		return
	elseif browser.isOpen() then
		browser.onIpc(event)
		return
	end
	if event == "open" then
		if not MENUS[name] then
			return
		end
		fromOverview = submap == "tvmenu-overview"
		enter(name, 0)
		openT = 0
		layer.setNeedsFrameTick(true)
		render()
	elseif not current then
		return
	elseif event == "select" then
		finish(false, current.items[sel].run)
	elseif event == "close" then
		finish(false)
	elseif event == "next" or event == "page" then
		turn(1)
	elseif event == "prev" then
		turn(-1)
	elseif event == "options" then
		-- LT: actions for what is on screen, wherever the ring is.
		if page ~= "window" then
			enter("window", -1)
			render()
		end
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

-- Every frame while open: the open and page animations, and the stick's
-- angle, keeping the last item when it springs back to the centre.
function onFrameTick(deltaMs)
	if not current then
		return
	end
	local dirty = openT < ANIM or pageT < ANIM
	local dt = tonumber(deltaMs) or 16
	openT += dt
	pageT += dt
	local x, y = stick()
	if x * x + y * y >= POINT * POINT then
		local n = #current.items
		-- Screen angle (y down), with item 1 at the top (-90) and the rest clockwise.
		local deg = math.deg(math.atan2(-y, x))
		local i = math.round((deg + 90) / (360 / n)) % n + 1
		dirty = dirty or i ~= sel
		sel = i
	end
	if dirty then
		render()
	end
end

render()
