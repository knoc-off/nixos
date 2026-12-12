-- The overview's selected window (= Hyprland's focused one) and what the
-- controller does there, at the bottom while scroll-overview is open.
-- IPC: show <{ class, title } JSON> | hide.
local parts = require("./parts.luau")

local HINTS = {
	{ { "A" }, "Open" },
	{ { "B" }, "Back" },
	{ { "LT" }, "Actions" },
	{ { "LB", "RB" }, "Switch" },
	{ { "Y" }, "Menu" },
}

local function show(payload)
	local ok, win = pcall(noctalia.json.decode, payload or "")
	win = if ok and type(win) == "table" then win else {}
	local selected = {}
	if type(win.class) == "string" and win.class ~= "" then
		selected = {
			ui.row({ key = "selected", gap = 16, align = "center", justify = "center" }, {
				parts.icon(win.class, 48),
				ui.label({
					key = "title",
					text = if type(win.title) == "string" and win.title ~= "" then win.title else win.class,
					fontSize = 28,
					fontWeight = "bold",
					maxWidth = 820,
					maxLines = 1,
				}),
			}),
		}
	end
	table.insert(selected, parts.hints(HINTS))
	layer.render(parts.card({ key = "card", gap = 14, align = "center", paddingH = 28 }, selected))
end

function onIpc(event, payload)
	if event == "show" then
		show(payload)
	else
		layer.render(parts.hidden())
	end
end

layer.render(parts.hidden())
