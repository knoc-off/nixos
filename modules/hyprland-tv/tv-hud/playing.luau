-- The shell's active media player, top right while scroll-overview is open,
-- with previous / play / next for the right pad's pointer.
-- IPC: show | hide.
local parts = require("./parts.luau")

local TV_REMOTE = "@tv_remote@"

local shown = false
local render

-- A round button that lights up under the pointer, like the ring's items.
local hovered = nil
local function control(cmd, glyph, busName)
	local on = hovered == cmd
	return ui.row({
		key = "control-" .. cmd,
		width = 52,
		height = 52,
		radius = 26,
		align = "center",
		justify = "center",
		fill = if on then "primary/0.3" else "surface_container_high",
		border = if on then "primary" else "on_surface/0.15",
		borderWidth = if on then 2 else 1,
		onClick = function()
			-- The player this card shows, as playerctl names it.
			noctalia.runAsync({ TV_REMOTE, "media", cmd, (busName:gsub("^org%.mpris%.MediaPlayer2%.", "")) })
		end,
		onHover = function(state)
			hovered = if state == "true" then cmd elseif hovered == cmd then nil else hovered
			render()
		end,
	}, { ui.glyph({ name = glyph, size = 26 }) })
end

function render()
	local player = shown and noctalia.mediaPlayer()
	if not player or player.title == "" then
		layer.render(parts.hidden())
		return
	end
	local artists = table.concat(player.artists or {}, ", ")
	local progress = if player.lengthMs > 0 then math.clamp(player.positionMs / player.lengthMs, 0, 1) else 0
	local playing = player.status == "Playing"
	layer.render(parts.card({ key = "card", gap = 10, minWidth = 360 }, {
		ui.row({ key = "track", gap = 14, align = "center" }, {
			ui.glyph({ name = if playing then "player-play" else "player-pause", size = 30, color = "primary" }),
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
		ui.row({ key = "controls", gap = 16, align = "center", justify = "center" }, {
			control("prev", "player-track-prev", player.busName),
			control("play", if playing then "player-pause" else "player-play", player.busName),
			control("next", "player-track-next", player.busName),
		}),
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
