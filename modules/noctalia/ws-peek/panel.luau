-- Payload from workspace-wallpaper-daemon (modules/hyprland/default.nix), JSON:
--   { mode = "strip" | "map",
--     ws = { { id, active, cols = { { { addr, class, focused, floating }, ... }, ... } }, ... } }
-- A column lists its stacked windows top to bottom. "strip" carries only the
-- active workspace; "map" every non-empty workspace of the focused monitor.

-- plugin.toml's width/height minus the card's own ~20px inner padding. The
-- strip is fixed-size, so its icons shrink to fit. The map's card fits its
-- rows; h is its max_height, past which the rows shrink instead.
local SIZE = { strip = { w = 440, h = 100 }, map = { w = 300, h = 420 } }
local GAP, LABEL_W, MAX_ROW_H = 6, 18, 64
local HIDE_MS = 2500 -- strip lifetime after the last update or hover

local mode = "strip"
local hideAt = 0
local hovered = {} -- addr -> true while the pointer is on that tile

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
		panel.close()
	end
end

-- appIconPath remembers the icons it finds but not the names it cannot find
-- directly: for those it stats every icon-theme directory again on each call.
-- One such window class per render (browser-exec's "firefox-agent" pop-out,
-- which is pinned to every workspace) used up the 25ms callback budget, and
-- three timeouts in a row get the panel disabled.
local icons = {} -- "class/size" -> path, or false for none

local function iconPath(class, size)
	local key = class .. "/" .. size
	if icons[key] == nil then
		icons[key] = noctalia.appIconPath(class, size) or false
	end
	return icons[key]
end

local function tile(w, size)
	local path = iconPath(w.class, size * 2)
	local icon = if path
		then ui.image({ path = path, width = size, height = size })
		else ui.glyph({ name = "apps", size = size })
	-- Every prop is set on every render: the reconciler keeps the old value of
	-- a prop that is merely absent, so a stale highlight would stay.
	return ui.row({
		flexGrow = 1,
		align = "center",
		justify = "center",
		radius = 10,
		fill = if w.focused then "primary/0.22" else "on_surface/0.07",
		border = if w.focused then "primary" else "on_surface/0.12",
		borderWidth = if w.focused then 2 else 1,
		opacity = if w.floating then 0.5 else 1,
		onClick = function()
			focus(w.addr)
		end,
		onHover = function(state)
			hovered[w.addr] = state == "true" or nil
			if state ~= "true" then
				hideAt = math.max(hideAt, noctalia.nowMs() + 1000)
			end
		end,
	}, { icon })
end

-- A miniature of one workspace: columns share the width, stacked windows share
-- their column's height.
local function workspace(cols, w, h)
	local tileW = (w - GAP * (#cols - 1)) / #cols
	local colNodes = {}
	for _, wins in ipairs(cols) do
		-- Sized per column, so one tall stack does not shrink every icon.
		local tileH = (h - GAP * (#wins - 1)) / #wins
		local size = math.max(8, math.floor(math.min(48, tileW - 8, tileH - 6)))
		local winNodes = {}
		for _, win in ipairs(wins) do
			table.insert(winNodes, tile(win, size))
		end
		table.insert(colNodes, ui.column({ flexGrow = 1, gap = GAP, align = "stretch" }, winNodes))
	end
	return ui.row({ flexGrow = 1, height = h, gap = GAP, align = "stretch" }, colNodes)
end

local function show(payload)
	local ok, data = pcall(noctalia.json.decode, payload or "")
	if not ok or type(data) ~= "table" or type(data.ws) ~= "table" or #data.ws == 0 then
		panel.render(ui.row())
		return
	end
	mode = if data.mode == "map" then "map" else "strip"
	local size = SIZE[mode]
	-- The handlers of the previous tree are gone; a still-hovered tile re-reports
	-- on the next pointer motion.
	hovered = {}

	if mode == "strip" then
		hideAt = noctalia.nowMs() + HIDE_MS
		panel.setWantsSecondTicks(true)
		panel.render(workspace(data.ws[1].cols, size.w, size.h))
		return
	end

	panel.setWantsSecondTicks(false)
	local n = #data.ws
	local rowH = math.min(MAX_ROW_H, (size.h - GAP * (n - 1)) / n)
	local rows = {}
	for _, ws in ipairs(data.ws) do
		table.insert(
			rows,
			ui.row({ height = rowH, gap = GAP, align = "center" }, {
				ui.label({
					text = tostring(ws.id),
					width = LABEL_W,
					textAlign = "center",
					color = if ws.active then "primary" else "on_surface/0.6",
				}),
				workspace(ws.cols, size.w - LABEL_W - GAP, rowH),
			})
		)
	end
	-- No flexGrow: the card's height is measured from this column.
	panel.render(ui.column({ gap = GAP, align = "stretch" }, rows))
end

function onOpen(payload)
	show(payload)
end

-- An already-open panel gets no second onOpen, so the daemon also sends this.
function onIpc(event, payload)
	if event == "show" then
		show(payload)
	end
end

-- Second ticks (strip only): hide once idle and not hovered.
function update()
	if mode == "strip" and next(hovered) == nil and noctalia.nowMs() >= hideAt then
		panel.setWantsSecondTicks(false)
		panel.close()
	end
end
