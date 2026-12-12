-- The shell's active media player, top right while scroll-overview is open.
-- IPC: show | hide.
local parts = require("./parts.luau")

local shown = false

local function render()
	local player = shown and noctalia.mediaPlayer()
	if not player or player.title == "" then
		layer.render(parts.hidden())
		return
	end
	local artists = table.concat(player.artists or {}, ", ")
	local progress = if player.lengthMs > 0 then math.clamp(player.positionMs / player.lengthMs, 0, 1) else 0
	layer.render(parts.card({ key = "card", gap = 10, minWidth = 360 }, {
		ui.row({ key = "track", gap = 14, align = "center" }, {
			ui.glyph({ name = if player.status == "Playing" then "player-play" else "player-pause", size = 30, color = "primary" }),
			ui.column({ key = "text", gap = 2 }, {
				ui.label({ key = "title", text = player.title, fontSize = 22, fontWeight = "bold", maxWidth = 460, maxLines = 1 }),
				ui.label({
					key = "by",
					text = if artists ~= "" then artists else player.identity,
					fontSize = 18,
					color = "on_surface/0.7",
					maxWidth = 460,
					maxLines = 1,
				}),
			}),
		}),
		ui.progress({ key = "progress", progress = progress, height = 4, radius = 2 }),
		parts.hints({ { { "X" }, "Play/pause" } }),
	}))
end

function onIpc(event)
	shown = event == "show"
	render()
end

function update()
	if shown then
		render()
	end
end

render()
