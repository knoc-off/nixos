-- Payload from workspace-wallpaper-daemon (modules/hyprland/default.nix), JSON:
--   { mode = "strip" | "map", view = { w, h },
--     ws = { { id, active, wins = { { addr, class, focused, floating, x, y, w, h }, ... } }, ... } }
-- Geometry is in logical pixels, relative to the monitor's usable area; `view`
-- is the size of that area, so a window outside 0..view.w is scrolled off
-- screen. wins are in draw order (floating last). "strip" carries only the
-- active workspace; "map" every non-empty workspace of the monitor.

-- Workspaces are drawn to scale: one screen height is rowH pixels, less when
-- the card would otherwise outgrow maxW x maxH. The surface fits the card.
local LIMIT = {
	strip = { rowH = 96, maxW = 900, maxH = 160 },
	map = { rowH = 56, maxW = 420, maxH = 420 },
}
local GAP, PAD, LABEL_W = 6, 10, 18
local HIDE_MS = 2500 -- strip lifetime after the last update or hover

local mode = "strip"
local shown = false
local hideAt = 0
local hovered = {} -- addr -> true while the pointer is on that tile

-- The layer is always mapped (see plugin.toml); hidden is an empty tree, which
-- shrinks the surface to 1x1. A row, not a column: a node of the card's type
-- would be reused and keep the card's fill and padding.
local function hide()
	shown = false
	hovered = {}
	layer.render(ui.row({ key = "hidden" }))
end

local function focus(addr)
	-- The address is spliced into Lua code for Hyprland, so accept nothing else.
	if type(addr) ~= "string" or not addr:match("^0x%x+$") then
		return
	end
	local code = 'hl.dispatch(hl.dsp.focus({ window = "address:' .. addr .. '" }))'
	if mode == "map" then
		-- Focus first: the open overview follows external focus, and closing it
		-- commits that window. _dispatch runs now; overview() outside a bind
		-- would only return a bind function.
		code ..= ' if hl.plugin.scrolloverview then hl.plugin.scrolloverview._dispatch("overview", "off") end'
	end
	noctalia.runAsync({ "hyprctl", "eval", code })
	if mode == "strip" then
		hide()
	end
end

-- appIconPath remembers the icons it finds but not the names it cannot find
-- directly: for those it stats every icon-theme directory again on each call.
-- One such window class per render (browser-exec's "firefox-agent" pop-out,
-- which is pinned to every workspace) used up the 25ms callback budget, and
-- three timeouts in a row get the entry disabled.
local icons = {} -- "class/size" -> path, or false for none

local function iconPath(class, size)
	local key = class .. "/" .. size
	if icons[key] == nil then
		icons[key] = noctalia.appIconPath(class, size) or false
	end
	return icons[key]
end

-- Props of one window. Every prop is set on every render: the reconciler keeps
-- the old value of a prop that is merely absent, so a stale highlight would stay.
local function tile(w)
	return {
		key = w.addr,
		align = "center",
		justify = "center",
		-- Opaque when floating: it is drawn over the tiled windows it covers.
		fill = if w.focused then "primary/0.22" elseif w.floating then "surface_container_high" else "on_surface/0.07",
		border = if w.focused then "primary" else "on_surface/0.12",
		borderWidth = if w.focused then 2 else 1,
		onClick = function()
			focus(w.addr)
		end,
		onHover = function(state)
			hovered[w.addr] = state == "true" or nil
			if state ~= "true" then
				hideAt = math.max(hideAt, noctalia.nowMs() + 1000)
			end
		end,
	}
end

-- A miniature of one workspace, w x h: every window where Hyprland has it, and
-- a frame around what is on screen. (x0, y0) is the map's origin and s its scale.
local function workspace(ws, view, x0, y0, s, w, h)
	local nodes, used = {}, 0
	-- There is no absolute positioning: a row lays its children out left to
	-- right and does not shrink them, so each one is translated from where the
	-- row put it (`used`) to where it belongs. Whole pixels keep `used` exact.
	local function place(props, children, x, y, pw, ph)
		props.width, props.height = pw, ph
		props.radius = math.min(8, pw / 4, ph / 4)
		props.translateX, props.translateY = math.round((x - x0) * s) - used, math.round((y - y0) * s)
		used += pw
		table.insert(nodes, ui.row(props, children))
	end
	for _, win in ipairs(ws.wins) do
		-- 1px inset: Hyprland's gaps vanish at this scale.
		local tw = math.max(4, math.round(win.w * s) - 2)
		local th = math.max(4, math.round(win.h * s) - 2)
		local size = math.floor(math.min(48, tw - 6, th - 6))
		local path = size >= 8 and iconPath(win.class, size * 2)
		local icon = if size < 8
			then {}
			elseif path then { ui.image({ path = path, width = size, height = size }) }
			else { ui.glyph({ name = "apps", size = size }) }
		place(tile(win), icon, win.x + 1 / s, win.y + 1 / s, tw, th)
	end
	-- Last, so it is drawn over the windows. It has no handlers, hence no input
	-- area: clicks reach the tiles under it.
	place(
		{ key = "view", border = "on_surface/0.6", borderWidth = 2 },
		{},
		0,
		0,
		math.round(view.w * s),
		math.round(view.h * s)
	)
	return ui.row({ width = w, height = h, align = "start", justify = "start" }, nodes)
end

local function show(payload)
	local ok, data = pcall(noctalia.json.decode, payload or "")
	local view = ok and type(data) == "table" and data.view
	if
		type(view) ~= "table"
		or type(view.w) ~= "number"
		or type(view.h) ~= "number"
		or view.w <= 0
		or view.h <= 0
		or type(data.ws) ~= "table"
		or #data.ws == 0
	then
		hide()
		return
	end
	mode = if data.mode == "map" then "map" else "strip"
	shown = true
	hideAt = noctalia.nowMs() + HIDE_MS
	-- The handlers of the previous tree are gone; a still-hovered tile re-reports
	-- on the next pointer motion.
	hovered = {}

	-- One box around the viewport and every window of every row, so the rows
	-- share a scale and their viewport frames line up.
	local x0, y0, x1, y1 = 0, 0, view.w, view.h
	for _, ws in ipairs(data.ws) do
		for _, w in ipairs(ws.wins) do
			x0, y0 = math.min(x0, w.x), math.min(y0, w.y)
			x1, y1 = math.max(x1, w.x + w.w), math.max(y1, w.y + w.h)
		end
	end
	local lim, n = LIMIT[mode], #data.ws
	local labelW = if mode == "map" then LABEL_W + GAP else 0
	local s = math.min(
		lim.rowH / view.h,
		(lim.maxW - labelW) / (x1 - x0),
		(lim.maxH - GAP * (n - 1)) / (n * (y1 - y0))
	)
	local w, h = math.round((x1 - x0) * s), math.round((y1 - y0) * s)

	local rows = {}
	for _, ws in ipairs(data.ws) do
		local map = workspace(ws, view, x0, y0, s, w, h)
		table.insert(
			rows,
			if mode == "strip"
				then map
				else ui.row({ key = tostring(ws.id), gap = GAP, align = "center" }, {
					ui.label({
						text = tostring(ws.id),
						width = LABEL_W,
						textAlign = "center",
						color = if ws.active then "primary" else "on_surface/0.6",
					}),
					map,
				})
		)
	end
	-- A layer has no card of its own.
	layer.render(ui.column({
		key = "card",
		gap = GAP,
		padding = PAD,
		fill = "surface",
		radius = 14,
		border = "on_surface/0.12",
		borderWidth = 1,
	}, rows))
end

function onIpc(event, payload)
	if event == "show" or (event == "update" and shown) then
		show(payload)
	elseif event == "hide" then
		hide()
	end
end

-- Every second: hide the strip once idle and not hovered.
function update()
	if shown and mode == "strip" and next(hovered) == nil and noctalia.nowMs() >= hideAt then
		hide()
	end
end
