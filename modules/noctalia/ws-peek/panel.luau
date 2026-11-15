-- Layout string from the daemon: columns joined by "|", stacked windows by "/",
-- each window a class with optional "*" (focused) and "~" (floating) prefixes.
--   kitty/kitty|*firefox|kitty/~mpv

-- The panel is fixed-size, so icons shrink to fit instead of the card growing.
-- W/H are plugin.toml's width/height minus the card's own ~20px inner padding.
local W, H, PAD, GAP = 440, 100, 0, 6

local function parse(layout)
	local cols, tallest = {}, 1
	for col in layout:gmatch("[^|]+") do
		local wins = {}
		for win in col:gmatch("[^/]+") do
			local flags, class = win:match("^([*~]*)(.*)$")
			table.insert(wins, {
				class = class,
				focused = flags:find("*", 1, true) ~= nil,
				floating = flags:find("~", 1, true) ~= nil,
			})
		end
		tallest = math.max(tallest, #wins)
		table.insert(cols, wins)
	end
	return cols, tallest
end

local function show(layout)
	local cols = parse(layout or "")
	if #cols == 0 then
		panel.render(ui.row())
		return
	end

	-- A miniature of the workspace: every window is a tile, columns share the
	-- card's width and stacked windows share their column's height.
	local tileW = (W - 2 * PAD - GAP * (#cols - 1)) / #cols

	local colNodes = {}
	for _, wins in ipairs(cols) do
		-- Sized per column, so one tall stack does not shrink every icon.
		local tileH = (H - 2 * PAD - GAP * (#wins - 1)) / #wins
		local size = math.max(8, math.floor(math.min(48, tileW - 8, tileH - 6)))
		local winNodes = {}
		for _, w in ipairs(wins) do
			local path = noctalia.appIconPath(w.class, size * 2)
			local icon = if path
				then ui.image({ path = path, width = size, height = size })
				else ui.glyph({ name = "apps", size = size })
			-- Every prop is set on every render: the reconciler keeps the old
			-- value of a prop that is merely absent, so a stale highlight stays.
			table.insert(
				winNodes,
				ui.row({
					flexGrow = 1,
					align = "center",
					justify = "center",
					radius = 10,
					fill = if w.focused then "primary/0.22" else "on_surface/0.07",
					border = if w.focused then "primary" else "on_surface/0.12",
					borderWidth = if w.focused then 2 else 1,
					opacity = if w.floating then 0.5 else 1,
				}, { icon })
			)
		end
		table.insert(colNodes, ui.column({ flexGrow = 1, gap = GAP, align = "stretch" }, winNodes))
	end

	panel.render(ui.row({ flexGrow = 1, padding = PAD, gap = GAP, align = "stretch" }, colNodes))
end

function onOpen(layout)
	show(layout)
end

-- An already-open panel gets no second onOpen, so the daemon also sends this.
function onIpc(event, payload)
	if event == "show" then
		show(payload)
	end
end

-- Self-check, run once at load: the daemon and this parser must agree.
do
	local cols, tallest = parse("kitty/kitty|*firefox|~mpv")
	assert(#cols == 3 and tallest == 2 and #cols[1] == 2)
	assert(cols[2][1].focused and cols[2][1].class == "firefox")
	assert(cols[3][1].floating and not cols[3][1].focused)
end
