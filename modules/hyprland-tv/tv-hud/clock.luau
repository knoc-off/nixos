-- Time, date and volume at the top while scroll-overview is open.
-- IPC: show | hide.
local parts = require("./parts.luau")

local WPCTL = "@wpctl@"

local shown = false
-- From `wpctl get-volume`, e.g. "Volume: 0.45 [MUTED]"; nil until read.
local volume, muted = nil, false

local function volumeRow()
	if not volume then
		return ui.row({ key = "volume" })
	end
	return ui.row({ key = "volume", gap = 12, align = "center", width = 300 }, {
		ui.glyph({
			name = if muted then "volume-off" elseif volume < 0.5 then "volume-2" else "volume",
			size = 26,
			color = if muted then "on_surface/0.5" else "on_surface",
		}),
		ui.progress({ key = "bar", progress = math.clamp(volume, 0, 1), height = 6, radius = 3, flexGrow = 1 }),
		ui.label({ key = "percent", text = math.round(volume * 100) .. "%", fontSize = 20, color = "on_surface/0.7" }),
	})
end

local function render()
	if not shown then
		layer.render(parts.hidden())
		return
	end
	layer.render(parts.card({ key = "card", align = "center", gap = 6, paddingH = 32 }, {
		ui.label({ key = "time", text = noctalia.formatTime(noctalia.timeFormat()), fontSize = 72, fontWeight = "bold" }),
		ui.label({ key = "date", text = noctalia.formatTime(noctalia.dateFormat()), fontSize = 24, color = "on_surface/0.7" }),
		volumeRow(),
	}))
end

-- The shell has no volume API for plugins, so ask WirePlumber.
local function readVolume()
	noctalia.runAsync({ WPCTL, "get-volume", "@DEFAULT_AUDIO_SINK@" }, function(result)
		local v = tonumber(result.stdout:match("Volume: ([%d.]+)"))
		volume, muted = v, v ~= nil and result.stdout:find("MUTED", 1, true) ~= nil
		render()
	end)
end

function onIpc(event)
	shown = event == "show"
	render()
	if shown then
		readVolume()
	end
end

-- Every second (the default interval): the minute turns over, and Back/Start
-- change the volume while the overview is open.
function update()
	if shown then
		readVolume()
	end
end

render()
