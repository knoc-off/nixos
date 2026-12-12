-- Wallpaper browser: each show's best frames (tv-wallpaper list,
-- modules/users/tv/wallpaper.nix), the ones a roll picks from first, one
-- show at a time. It shares the ring's layer and submap: the ring's Wallpaper
-- page opens it, and ring.luau hands it the submap's events. A always leaves the submap (hyprland.lua), so
-- select closes the browser whatever it does.
-- Vibecoded (AI-written, reviewed only by testing it on the TV).
local parts = require("./parts.luau")

local TV_REMOTE, HYPRCTL = "@tv_remote@", "@hyprctl@"

-- 5 x 3 tiles of 16:9 fit the 1920x1080 logical screen with room for the
-- header and hints; longer lists scroll a row at a time, or a screen with the
-- grips.
local COLS, ROWS, W, H, GAP = 5, 3, 300, 169, 12

-- LT cycles them (the `options` event, hyprland.lua). Similar keeps look-alikes
-- together (`near`, from list); Color goes round the hue wheel from red, with
-- colourless frames last.
local ORDERS = { "Best", "Similar", "Color", "Shuffle" }

local M = {}
local isOpen = false
local shows, status = nil, nil -- shows: nil while `list` runs
local cur, sel, top = 1, 1, 0 -- show, frame, first visible row (0-based)
local order, view = 1, nil -- view: the current show's frames in ORDERS[order]

local render

-- Shows the current show in the current order, from its first frame.
local function reorder()
	local show = shows and shows[cur]
	sel, top, view = 1, 0, show and table.clone(show.frames)
	if not view or ORDERS[order] == "Best" then
		return
	elseif ORDERS[order] == "Similar" then
		table.sort(view, function(a, b)
			return a.near < b.near
		end)
	elseif ORDERS[order] == "Color" then
		local best = {}
		for i, f in ipairs(show.frames) do
			best[f] = i
		end
		table.sort(view, function(a, b)
			if (a.hue == nil) ~= (b.hue == nil) then
				return a.hue ~= nil
			elseif a.hue ~= b.hue then
				return a.hue < b.hue
			end
			return best[a] < best[b]
		end)
	else
		for i = #view, 2, -1 do
			local j = math.random(i)
			view[i], view[j] = view[j], view[i]
		end
	end
end

local function close()
	isOpen, shows = false, nil
	render()
end

local function choose(f)
	close()
	if f then
		noctalia.runAsync({ TV_REMOTE, "wallpaper", "set", f.thumb })
	end
end

local function tile(i, f)
	local selected = i == sel
	-- The fill shows through the padding as the selection frame. A column, as
	-- a box takes neither children nor padding.
	return ui.column({
		key = "tile-" .. i,
		width = W,
		height = H,
		padding = 4,
		radius = 10,
		fill = if selected then "primary" else "surface_container_high",
		onClick = function()
			noctalia.runAsync({ HYPRCTL, "eval", "tv_menu_leave()" })
			choose(f)
		end,
		onHover = function(state)
			if state == "true" and sel ~= i then
				sel = i
				render()
			end
		end,
	}, {
		ui.image({ key = "thumb-" .. i, path = f.thumb, width = W - 8, height = H - 8, fit = "cover" }),
	})
end

function render()
	if not isOpen then
		layer.render(parts.hidden())
		return
	end
	local show = shows and shows[cur]
	local body
	if not show then
		body = { ui.label({ key = "status", text = status or "Loading...", fontSize = 22, color = "on_surface/0.7" }) }
	else
		body = {}
		local lastRow = (#view - 1) // COLS
		for r = top, math.min(top + ROWS - 1, lastRow) do
			local tiles = {}
			for c = 1, COLS do
				local i = r * COLS + c
				if view[i] then
					table.insert(tiles, tile(i, view[i]))
				end
			end
			table.insert(body, ui.row({ key = "row-" .. r, gap = GAP }, tiles))
		end
	end
	local f = show and view[sel]
	layer.render(parts.card({ key = "browser", gap = 16, padding = 24 }, {
		ui.row({ key = "header", gap = 16, align = "center" }, {
			ui.label({
				key = "show",
				text = if show then show.name .. "  " .. cur .. "/" .. #shows else "Wallpapers",
				fontSize = 26,
				fontWeight = "bold",
			}),
			ui.label({
				key = "frame",
				text = if f
					then string.format("%s   score %.2f%s   %d/%d", f.where, f.score, if f.roll then "   in rolls" else "", sel, #view)
					else "",
				fontSize = 20,
				color = "on_surface/0.6",
			}),
		}),
		ui.column({ key = "grid", gap = GAP }, body),
		parts.hints({
			{ { "LB", "RB" }, "Show" },
			{ { "Grip" }, "Page" },
			{ { "LT" }, "Order: " .. ORDERS[order] },
			{ { "A" }, "Set" },
			{ { "B" }, "Close" },
		}),
	}))
end

function M.open()
	isOpen, shows, status, cur, order = true, nil, nil, 1, 1
	reorder()
	render()
	noctalia.runAsync({ TV_REMOTE, "wallpaper", "list" }, function(result)
		if not isOpen or shows then
			return
		end
		local ok, list = pcall(noctalia.json.decode, result.stdout)
		if ok and type(list) == "table" then
			shows, status = list, if #list == 0 then "Nothing indexed yet" else nil
		else
			shows, status = {}, "tv-wallpaper list failed"
		end
		reorder()
		render()
	end)
end

function M.isOpen()
	return isOpen
end

local STEP = { up = -COLS, down = COLS, left = -1, right = 1 }

function M.onIpc(event)
	local show = shows and shows[cur]
	if event == "close" then
		close()
	elseif event == "select" then
		choose(show and view[sel])
	elseif not show then
		return
	elseif event == "next" or event == "prev" then
		cur = (cur + (if event == "next" then 0 else -2)) % #shows + 1
		reorder()
		render()
	elseif event == "options" then
		order = order % #ORDERS + 1
		reorder()
		render()
	elseif event == "page" then
		-- Both grips send it (hyprland.lua): a screen down, then back to the top.
		local nextTop = top + ROWS
		if nextTop > (#view - 1) // COLS then
			nextTop = 0
		end
		sel, top = nextTop * COLS + 1, nextTop
		render()
	elseif STEP[event] then
		local n, row = #view, (sel - 1) // COLS
		local i = sel + STEP[event]
		-- Down onto a short last row lands on its last frame.
		if event == "down" and i > n and row < (n - 1) // COLS then
			i = n
		end
		local sideways = event == "left" or event == "right"
		if i < 1 or i > n or (sideways and (i - 1) // COLS ~= row) then
			return
		end
		sel = i
		row = (sel - 1) // COLS
		top = math.clamp(top, row - ROWS + 1, row)
		render()
	end
end

return M
