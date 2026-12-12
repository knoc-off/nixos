-- B (Esc) on the remote: the first press pauses and asks, a second one within
-- CONFIRM seconds stops (position kept). A stray B from the sofa should not
-- end the film. Bound in input.conf as `script-binding back/back`; the open
-- menu takes Esc for itself first.
-- Vibecoded (AI-written, reviewed only by testing it on the TV).

local CONFIRM = 5
local armed_until = 0

mp.add_key_binding(nil, "back", function()
	local now = mp.get_time()
	if now < armed_until then
		mp.command("quit-watch-later")
		return
	end
	mp.set_property_bool("pause", true)
	armed_until = now + CONFIRM
	mp.osd_message("Paused. Press B again to stop", CONFIRM)
end)

-- Playing again (A or X) cancels the question.
mp.observe_property("pause", "bool", function(_, paused)
	if paused == false and armed_until > 0 then
		armed_until = 0
		mp.osd_message("", 0)
	end
end)
