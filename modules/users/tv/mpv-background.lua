-- mpv has no use in the background on the TV: leaving it pauses, and if it
-- is still unfocused after GRACE seconds it quits (position kept). The grace
-- covers an accidental window switch.
-- Vibecoded (AI-written, reviewed only by testing it on the TV).

local utils = require("mp.utils")

local GRACE = 10
local was_focused, timer = false, nil

-- The launcher (a layer surface) takes keyboard focus too, but Hyprland's
-- active window stays mpv: that is not leaving it, however long it is open.
local function still_active()
	local r = mp.command_native({
		name = "subprocess",
		args = { "@hyprctl@", "activewindow", "-j" },
		capture_stdout = true,
		playback_only = false,
	})
	local window = r.status == 0 and utils.parse_json(r.stdout)
	return window and window.pid == mp.get_property_number("pid")
end

local function check()
	if still_active() then
		timer = mp.add_timeout(GRACE, check)
	else
		mp.command("quit-watch-later")
	end
end

mp.observe_property("focused", "bool", function(_, focused)
	if focused then
		if timer then
			timer:kill()
			timer = nil
		end
	elseif focused == false and was_focused then
		-- Only on losing focus: a new window is unfocused until Hyprland
		-- focuses it, and must not start paused.
		mp.set_property_bool("pause", true)
		timer = mp.add_timeout(GRACE, check)
	end
	was_focused = focused == true
end)
