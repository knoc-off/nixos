-- Ring menu for the Steam Controller: one ring of pages, LB/RB between them
-- (the tab strip under the disc). Y always opens it on Apps; LT in the
-- overview opens it on Window, for the selected window. Both binds live in
-- hyprland-tv/hyprland.lua, which also enters a Hyprland submap whose binds
-- send these IPC events:
--   open <page> <submap> | up | down | left | right | prev | next | page |
--   options | select | close
-- Those binds leave the submap themselves; a click on an item has to leave it
-- from here (tv_menu_leave in hyprland.lua).
--
-- While open the layer covers the whole screen and dims it (a click on the
-- dimmed part closes the ring); closed, it is 1x1 and empty. hyprland.lua
-- orders this layer under the HUD's other cards, so the overview's clock and
-- player stay bright and clickable above the dim.
local parts = require("./parts.luau")
local browser = require("./browser.luau")

local TV_REMOTE, HYPRCTL = "@tv_remote@", "@hyprctl@"

local function dispatch(code)
	return { HYPRCTL, "dispatch", code }
end

local OVERVIEW_OFF = { HYPRCTL, "eval", 'hl.plugin.scrolloverview._dispatch("overview", "off")' }

-- The shell's media player (what the overview's player card shows), and its
-- name for playerctl.
local function player()
	local p = noctalia.mediaPlayer()
	if p and p.title ~= "" then
		return p, (p.busName:gsub("^org%.mpris%.MediaPlayer2%.", ""))
	end
	return nil, nil
end

local function media(cmd)
	return function()
		local _, name = player()
		return { TV_REMOTE, "media", cmd, name }
	end
end

local function toWorkspace(n)
	return {
		label = "To " .. n,
		about = "Move this window to workspace " .. n,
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

-- Items whose look follows some state, set as their page comes up (enter) or
-- on every frame (PLAY).
local FULLSCREEN = {
	run = {
		HYPRCTL,
		"eval",
		-- Out of the overview first, onto the selected window.
		'hl.plugin.scrolloverview._dispatch("overview", "off") hl.dispatch(hl.dsp.window.fullscreen({ mode = "fullscreen", action = "toggle" }))',
	},
}
local function setFullscreen(on)
	-- With windows tiled to fill the screen, fullscreen looks the same either
	-- way but still matters (direct scanout, the idle inhibit rule, Firefox's
	-- toolbars), so the item says which way it goes.
	FULLSCREEN.label = if on then "Exit fullscreen" else "Fullscreen"
	FULLSCREEN.about = if on then "Back to a tile on the tape" else "Fill the screen, no toolbars"
	FULLSCREEN.glyph = if on then "minimize" else "maximize"
end
setFullscreen(false)

local PLAY = { run = media("play") }
local DIALOG = { label = "Dialogue boost", glyph = "speakerphone", run = { TV_REMOTE, "dialog" } }
local function setDialog(on)
	DIALOG.active = on
	DIALOG.about = if on then "On: voices louder. Press to turn off" else "Off. Press for louder voices"
end
setDialog(false)

-- Items start at the top and go clockwise; the first is selected on open, so
-- it is the most likely pick and never a destructive one. With 4 or 8 items
-- the stick's four directions land exactly on items: the 4-item pages are a
-- d-pad, and on Apps Sleep sits at the bottom, opposite Jellyfin. `icon` is an
-- app id for noctalia.appIconPath, `glyph` a Tabler name, `about` the line
-- under the name in the centre, `danger` turns the selection red, `active`
-- marks a toggle that is on. `run` is an argv, or a function returning one.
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
			{ label = "Close", about = "Quit this app", glyph = "x", danger = true, run = { TV_REMOTE, "close" } },
		},
	},
	apps = {
		title = "Apps",
		items = {
			{ label = "Jellyfin", about = "Films and shows", icon = "org.jellyfin.JellyfinDesktop", run = { TV_REMOTE, "app", "jellyfin" } },
			{ label = "Spotify", about = "Music", icon = "spotify", run = { TV_REMOTE, "app", "spotify" } },
			{ label = "Firefox", about = "The web", icon = "firefox", run = { TV_REMOTE, "app", "firefox" } },
			{ label = "Moonlight", about = "Games from the PC", icon = "com.moonlight_stream.Moonlight", run = { TV_REMOTE, "app", "moonlight" } },
			{ label = "Sleep", about = "Turn the TV off", glyph = "zzz", danger = true, run = { TV_REMOTE, "sleep" } },
			{ label = "mGBA", about = "Game Boy Advance", icon = "io.mgba.mGBA", run = dispatch('hl.dsp.exec_cmd("mgba-qt")') },
			{ label = "Search", about = "Find any app", glyph = "search", run = { TV_REMOTE, "launcher" } },
			-- Also on the Wallpaper page; here as the one-press roll it always was.
			{ label = "Wallpaper", about = "Roll a new wallpaper", glyph = "dice-5", run = { TV_REMOTE, "wallpaper" } },
		},
	},
	media = {
		title = "Playing",
		items = {
			PLAY,
			{ label = "Next", about = "Skip to the next track", glyph = "player-track-next", run = media("next") },
			DIALOG,
			{ label = "Previous", about = "Back to the previous track", glyph = "player-track-prev", run = media("prev") },
		},
	},
	wallpaper = {
		title = "Wallpaper",
		items = {
			{ label = "New", about = "Roll a new frame", glyph = "dice-5", run = { TV_REMOTE, "wallpaper" } },
			{ label = "Not this", about = "Ban this frame and its look-alikes", glyph = "thumb-down", run = { TV_REMOTE, "wallpaper", "nope" } },
			{ label = "Slideshow", about = "A new frame every few minutes, until a button", glyph = "slideshow", run = { TV_REMOTE, "slideshow" } },
			-- Reopens the submap the item just left, for browser.luau.
			{ label = "Browse", about = "Pick a frame, show by show", glyph = "photo", run = { HYPRCTL, "eval", 'tv_menu_open("wallpapers", "tvmenu-browser")' } },
		},
	},
}
-- LB/RB order, wrapping. Apps is the home page; Window is one press left of
-- it, so "Y, LB, A" is fullscreen for whatever is on screen.
local PAGES = { "window", "apps", "media", "wallpaper" }

-- The disc, the circle the item centres sit on, and an item. The centre text
-- (CENTRE) clears the items for up to 8 of them.
local SIZE, RADIUS, ITEM, CENTRE = 620, 225, 116, 240
-- The selected item sits this much further out.
local LIFT = 14
-- The stick's dot moves inside a circle of this radius.
local AIM = 140
-- Animation, in ms: open and page change; each item's open starts STAGGER
-- after the one before it; a page slides in from SLIDE px aside.
local ANIM, STAGGER, CLOSE, SLIDE = 160, 18, 110, 48
-- How dark the screen behind the ring gets.
local DIM = 0.55

local page, current, sel = nil, nil, 1
-- false while the ring fades out after a choice; current is nil once gone.
local isOpen = false
local fromOverview = false
-- Focused window's title, for the Window page's centre.
local windowTitle = nil
-- ms since open / since the page changed / since closing, and the side the
-- page came from.
local openT, pageT, closeT, pageDir = 0, ANIM, 0, 0
-- The stick as last drawn, and ms since the Playing page last redrew its
-- position bar.
local stickX, stickY, playerT = 0, 0, 0

-- The stick, from steam-controller-keymap (modules/users/tv): "x y", x right
-- and y up, each -1..1. Pushed past POINT, it points at an item by angle.
local STICK_FILE = "/run/steam-controller/stick"
local POINT = 0.5

local function stick()
	local x, y = (noctalia.readFile(STICK_FILE) or ""):match("^(%S+) (%S+)")
	return tonumber(x) or 0, tonumber(y) or 0
end

-- Item i of n, as an offset from the centre (screen y grows downward).
local function pos(i, n, r)
	local a = math.rad(-90 + (i - 1) * 360 / n)
	return math.cos(a) * (r or RADIUS), math.sin(a) * (r or RADIUS)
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

local function ease(t, length)
	return 1 - (1 - math.clamp(t / (length or ANIM), 0, 1)) ^ 3
end

local render

local FULL = { "top", "bottom", "left", "right" }
local function cover(on)
	noctalia.layer.configure("ring", { anchors = if on then FULL else {}, exclusiveZone = -1 })
end

-- Shows a page; dir is the side it slides in from (-1 left, 1 right, 0 none).
local function enter(name, dir)
	page, current, sel = name, MENUS[name], 1
	pageT, pageDir = if dir == 0 then ANIM else 0, dir
	if name == "media" then
		noctalia.runAsync({ TV_REMOTE, "dialog", "status" }, function(result)
			setDialog((result.stdout or ""):match("^on") ~= nil)
			if page == "media" and isOpen then
				render()
			end
		end)
	elseif name == "window" then
		-- Shown as "Fullscreen" until hyprctl answers, a few ms later.
		setFullscreen(false)
		windowTitle = nil
		noctalia.runAsync({ HYPRCTL, "-j", "activewindow" }, function(result)
			local ok, win = pcall(noctalia.json.decode, result.stdout)
			win = if ok and type(win) == "table" then win else {}
			-- fullscreen is a mode bitmask: 1 maximized, 2 fullscreen.
			setFullscreen(bit32.band(tonumber(win.fullscreen) or 0, 2) ~= 0)
			windowTitle = if type(win.title) == "string" and win.title ~= "" then win.title else win.class
			if page == "window" and isOpen then
				render()
			end
		end)
	end
end

-- Gone for good: back to 1x1, nothing drawn, no ticks.
local function hide()
	current, isOpen = nil, false
	layer.setNeedsFrameTick(false)
	render()
	cover(false)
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
	if not isOpen then
		return
	end
	if type(run) == "function" then
		run = run()
	end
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
	-- Fades out (onFrameTick), then hide().
	isOpen, closeT = false, 0
	chain(cmds)
end

local function item(i, it)
	local selected = i == sel
	local accent = if it.danger then "error" else "primary"
	-- Items pop in one after another, clockwise from the top.
	local shown = ease(openT - (i - 1) * STAGGER)
	return {
		key = "item-" .. it.label,
		align = "center",
		justify = "center",
		radius = ITEM / 2,
		fill = if selected then accent .. "/0.3" elseif it.active then "primary/0.15" else "surface_container_high",
		border = if selected then accent elseif it.active then "primary/0.7" else "on_surface/0.15",
		borderWidth = if selected or it.active then 3 else 1,
		scale = (if selected then 1.12 else 1) * (0.6 + 0.4 * shown),
		opacity = (if selected then 1 else 0.7) * shown,
		onClick = function()
			finish(true, it.run)
		end,
		onHover = function(state)
			if state == "true" and isOpen and sel ~= i then
				sel = i
				render()
			end
		end,
	}, {
		if it.icon then parts.icon(it.icon, 60) else ui.glyph({ name = it.glyph, size = 60 }),
	}
end

-- "[LB] Window  Apps  Playing  Wallpaper [RB] | [A] Select [B] Close", the
-- current page lit; a click on a page name goes there.
local function tabs()
	local nodes = { parts.button("LB") }
	for _, name in ipairs(PAGES) do
		local on = name == page
		table.insert(
			nodes,
			ui.row({
				key = "tab-" .. name,
				onClick = function()
					if isOpen and not on then
						local from, to = table.find(PAGES, page) or 1, table.find(PAGES, name) or 1
						enter(name, if to > from then 1 else -1)
						render()
					end
				end,
			}, {
				ui.label({
					text = MENUS[name].title,
					fontSize = 20,
					fontWeight = if on then "bold" else nil,
					color = if on then "primary" else "on_surface/0.55",
				}),
			})
		)
	end
	table.insert(nodes, parts.button("RB"))
	table.insert(nodes, ui.box({ key = "divider", width = 1, height = 28, fill = "on_surface/0.2" }))
	table.insert(nodes, parts.hints({ { { "A" }, "Select" }, { { "B" }, "Close" } }))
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
		-- A click on the strip's background is not one on the dim.
		onClick = function() end,
	}, nodes)
end

-- The centre: what the page is about (the window, the track), the selected
-- item and what it does.
local function centre(it)
	local title = current.title
	local nodes = {}
	if page == "window" and windowTitle then
		title = windowTitle
	elseif page == "media" then
		local p = player()
		title = if p then p.title else "Nothing playing"
		if p and p.lengthMs > 0 then
			nodes[1] = ui.progress({
				key = "position",
				progress = math.clamp(p.positionMs / p.lengthMs, 0, 1),
				width = 150,
				height = 4,
				radius = 2,
			})
		end
	end
	table.insert(nodes, 1, ui.label({ key = "title", text = title, fontSize = 18, color = "on_surface/0.6", maxWidth = CENTRE, maxLines = 1 }))
	table.insert(nodes, ui.label({ key = "label", text = it.label, fontSize = 30, fontWeight = "bold", maxWidth = CENTRE, maxLines = 1, textAlign = "center" }))
	table.insert(nodes, ui.label({ key = "about", text = it.about or "", fontSize = 17, color = "on_surface/0.75", maxWidth = CENTRE - 20, maxLines = 2, textAlign = "center" }))
	return nodes
end

function render()
	if not current then
		layer.render(parts.hidden())
		return
	end
	if page == "media" then
		local p = player()
		local playing = p and p.status == "Playing"
		PLAY.label = if playing then "Pause" else "Play"
		PLAY.glyph = if playing then "player-pause" else "player-play"
		local by = p and table.concat(p.artists or {}, ", ")
		PLAY.about = if not p then "Nothing to play" elseif by ~= "" then by else p.identity
	end
	local shown = if isOpen then ease(openT) else 1 - ease(closeT, CLOSE)
	local slid = ease(pageT)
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
	-- The stick's travel, and a dot where it points (the Apex ping wheel's
	-- cursor): you see the aim before the selection snaps to it.
	place(ui.box, { key = "track", radius = AIM, border = "on_surface/0.08", borderWidth = 2 }, {}, 0, 0, AIM * 2, AIM * 2)
	local reach = math.sqrt(stickX * stickX + stickY * stickY)
	-- A diagonal can read past 1; keep the dot on the track.
	local k = AIM / math.max(reach, 1)
	place(ui.box, {
		key = "aim",
		radius = 9,
		fill = "primary",
		opacity = math.clamp((reach - 0.15) / 0.35, 0, 1),
	}, {}, stickX * k, -stickY * k, 18, 18)
	local items = current.items
	for i, it in ipairs(items) do
		local props, children = item(i, it)
		props.opacity *= slid
		local x, y = pos(i, #items, if i == sel then RADIUS + LIFT else RADIUS)
		place(ui.column, props, children, x + slide, y, ITEM, ITEM)
	end
	place(
		ui.column,
		{ key = "centre", align = "center", justify = "center", gap = 6, opacity = slid },
		centre(items[sel]),
		slide,
		0,
		CENTRE,
		170
	)
	layer.render(ui.column({
		key = "dim",
		-- The layer's own wrapper column stretches width only
		-- (plugin_layer.cpp); this takes the full height too.
		flexGrow = 1,
		align = "center",
		justify = "center",
		gap = 20,
		fill = string.format("#000000%02x", math.round(255 * DIM)),
		opacity = shown,
		onClick = function()
			finish(true)
		end,
	}, {
		ui.row({
			key = "ring",
			width = SIZE,
			height = SIZE,
			align = "start",
			justify = "start",
			scale = 0.94 + 0.06 * shown,
			-- A click on the disc between items is not one on the dim.
			onClick = function() end,
		}, nodes),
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
		-- The ring may still be fading out; the browser takes the layer.
		if current then
			hide()
		end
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
		isOpen, openT = true, 0
		stickX, stickY = 0, 0
		enter(name, 0)
		cover(true)
		layer.setNeedsFrameTick(true)
		render()
	elseif not isOpen then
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

-- Every frame while shown: the animations, the stick (its dot, and its angle
-- picking an item, kept when it springs back to the centre) and the Playing
-- page's position bar.
function onFrameTick(deltaMs)
	if not current then
		return
	end
	local dt = tonumber(deltaMs) or 16
	if not isOpen then
		closeT += dt
		if closeT >= CLOSE then
			hide()
		else
			render()
		end
		return
	end
	local n = #current.items
	local dirty = openT < ANIM + (n - 1) * STAGGER or pageT < ANIM
	openT += dt
	pageT += dt
	local x, y = stick()
	if math.abs(x - stickX) + math.abs(y - stickY) > 0.02 then
		stickX, stickY, dirty = x, y, true
	end
	if x * x + y * y >= POINT * POINT then
		-- Screen angle (y down), with item 1 at the top (-90) and the rest clockwise.
		local deg = math.deg(math.atan2(-y, x))
		local i = math.round((deg + 90) / (360 / n)) % n + 1
		dirty = dirty or i ~= sel
		sel = i
	end
	if page == "media" then
		playerT += dt
		if playerT >= 500 then
			playerT, dirty = 0, true
		end
	end
	if dirty then
		render()
	end
end

render()
