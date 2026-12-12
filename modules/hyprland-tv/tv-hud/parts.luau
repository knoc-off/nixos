-- Pieces shared by the tv-hud layers.
local M = {}

-- The layer is always mapped (plugin.toml); hidden is an empty tree, which
-- shrinks the surface to 1x1. A row, not a column: a node of the card's type
-- would be reused and keep the card's fill and padding (see ws-peek).
function M.hidden()
	return ui.row({ key = "hidden" })
end

-- Same look as the ws-peek minimap next to it.
function M.card(props, children)
	props.fill = "surface"
	props.radius = 18
	props.border = "on_surface/0.12"
	props.borderWidth = 1
	props.padding = props.padding or 16
	return ui.column(props, children)
end

-- Face-button colours as printed on the Steam Controller.
local FACE = { A = "#3fa34d", B = "#d64541", X = "#3b7dd8", Y = "#e0a526" }

-- A controller button: a coloured disc for A/B/X/Y, a grey pill for the rest.
function M.button(name)
	local face = FACE[name]
	return ui.row({
		key = "button-" .. name,
		align = "center",
		justify = "center",
		width = if face then 32 else nil,
		height = 32,
		paddingH = if face then 0 else 10,
		radius = 16,
		fill = face or "on_surface/0.2",
	}, {
		ui.label({ text = name, fontSize = 17, fontWeight = "bold", color = if face then "#ffffff" else "on_surface" }),
	})
end

-- "[A] Open": the buttons, then what they do.
function M.hint(buttons, text)
	local nodes = {}
	for _, b in ipairs(buttons) do
		table.insert(nodes, M.button(b))
	end
	table.insert(nodes, ui.label({ text = text, fontSize = 20, color = "on_surface/0.85" }))
	return ui.row({ key = "hint-" .. text, gap = 8, align = "center" }, nodes)
end

function M.hints(list)
	local nodes = {}
	for _, h in ipairs(list) do
		table.insert(nodes, M.hint(h[1], h[2]))
	end
	return ui.row({ key = "hints", gap = 28, align = "center", justify = "center" }, nodes)
end

-- appIconPath stats every icon-theme directory again for names it cannot find
-- (ws-peek hit the callback budget that way), so misses are cached too.
local icons = {} -- "name/size" -> path, or false for none
function M.icon(name, size)
	local key = name .. "/" .. size
	if icons[key] == nil then
		icons[key] = noctalia.appIconPath(name, size * 2) or false
	end
	return if icons[key] then ui.image({ path = icons[key], width = size, height = size }) else ui.glyph({ name = "apps", size = size })
end

return M
