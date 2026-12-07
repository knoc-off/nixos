-- Match the TV output to the video while it plays, restore afterwards:
--  * refresh rate: at a fixed 60 Hz, 24/25 fps content judders (3:2 and 2.4
--    pulldown) and mpv's interpolation ghosts high-contrast motion instead of
--    fixing it, so switch the mode like every TV box does.
--  * HDR: PQ/HLG video switches the output to 10-bit + cm "hdr" so the TV gets
--    a real HDR10 signal. Hyprland 0.56's render:cm_auto_hdr did not do this
--    on its own here. SDR video and the desktop stay 8-bit sRGB, since SDR
--    mapped into HDR mode looks dimmer/flatter.
-- Hyprland on this host uses the Lua config parser, so `hyprctl keyword
-- monitor` is refused; hl.monitor via eval is the supported path. That call
-- merges with the existing rule (omitted bitdepth/cm keep their old values),
-- so every call passes all three.
local utils = require("mp.utils")
local msg = require("mp.msg")
local hyprctl = "@hyprctl@"
local orig -- output state to restore, set on first switch

local function run(args)
	local r = mp.command_native({
		name = "subprocess",
		args = args,
		capture_stdout = true,
		capture_stderr = true,
		playback_only = false,
	})
	if r.status ~= 0 then
		-- Typical cause: no HYPRLAND_INSTANCE_SIGNATURE in the environment.
		msg.warn(string.format("%s failed (%s): %s", table.concat(args, " "), tostring(r.status), r.stderr or r.error_string or ""))
		return nil
	end
	return r.stdout
end

-- Also to the journal: mpv's own log is kept nowhere, and the journal is where
-- a "no signal" gets lined up against what the output was told to do.
local function log(s)
	msg.info(s)
	run({ "@logger@", "-t", "mpv-refresh-rate", s })
end

local function monitor()
	local out = run({ hyprctl, "-j", "monitors" })
	local list = out and utils.parse_json(out)
	if not list then
		msg.warn("no monitor list from hyprctl")
		return nil
	end
	for _, m in ipairs(list) do
		if m.focused then
			return m
		end
	end
	return list[1]
end

-- The monitor's current output as { rate, bitdepth, cm }.
local function current(m)
	return {
		rate = m.refreshRate,
		bitdepth = (m.currentFormat or ""):find("2101010") and 10 or 8,
		cm = m.colorManagementPreset or "srgb",
	}
end

local function same(a, b)
	-- availableModes rounds to 2 decimals while refreshRate is exact, so a
	-- tolerance; tighter than the 0.02 gap between 23.98 and 24.00.
	return math.abs(a.rate - b.rate) < 0.015 and a.bitdepth == b.bitdepth and a.cm == b.cm
end

local function apply(m, s)
	log(string.format("%s -> %dx%d@%.2f %d-bit %s", m.name, m.width, m.height, s.rate, s.bitdepth, s.cm))
	run({
		hyprctl,
		"eval",
		string.format(
			'hl.monitor({ output = %q, mode = "%dx%d@%.2f", position = "%dx%d", scale = %s, bitdepth = %d, cm = %q })',
			m.name, m.width, m.height, s.rate, m.x, m.y, m.scale, s.bitdepth, s.cm
		),
	})
end

-- Smallest integer multiple of fps that is >= 48 Hz and offered at the
-- current resolution (25 -> 50, 29.97 -> 59.94), else fps itself (24 -> 24,
-- 23.976 -> 23.98), else nil. HDR takes fps itself first: the DP link
-- (HBR2 x4, no DSC) has no room for 10 bpc at 4K50/60, and i915 then
-- silently sends 8 bpc PQ (banding); 4K at <= 30 Hz gets the full 10 bpc.
local function pick(fps, m, hdr)
	local rates = {}
	for _, s in ipairs(m.availableModes or {}) do
		local w, h, r = s:match("^(%d+)x(%d+)@([%d%.]+)Hz$")
		if tonumber(w) == m.width and tonumber(h) == m.height then
			rates[#rates + 1] = tonumber(r)
		end
	end
	-- Closest offered rate, not the first within tolerance: 23.976 fps must
	-- get 23.98 Hz, not 24.00 (a dropped frame every ~40 s).
	local function has(t)
		local best
		for _, r in ipairs(rates) do
			if math.abs(r - t) < 0.05 and (not best or math.abs(r - t) < math.abs(best - t)) then
				best = r
			end
		end
		return best
	end
	if hdr and has(fps) then
		return has(fps)
	end
	for k = 1, 3 do
		local t = fps * k
		if t >= 48 and has(t) then
			return has(t)
		end
	end
	return has(fps)
end

local function restore()
	if not orig then
		return
	end
	local m = monitor()
	if m and not same(current(m), orig) then
		apply(m, orig)
		-- The Hisense projector sometimes misses the switch back to 4K60
		-- (594 MHz, scrambled) and shows "no signal" while i915 and its own
		-- SCDC status both report a locked link; a DPMS off/on re-sync brings
		-- it back. Detached: mpv is exiting and must not wait on the sleeps.
		local dpms = hyprctl .. " dispatch 'hl.dsp.dpms({ action = \"%s\" })'"
		log("restored, re-syncing " .. m.name)
		mp.command_native({
			name = "subprocess",
			args = { "/bin/sh", "-c", "sleep 1; " .. dpms:format("disable") .. "; sleep 2; " .. dpms:format("enable") },
			detach = true,
			playback_only = false,
		})
	end
	orig = nil
end

local function switch()
	local p = mp.get_property_native("video-params")
	if not p then
		return
	end
	local m = monitor()
	if not m then
		return
	end
	local now = current(m)
	local base = orig or now
	local fps = mp.get_property_number("container-fps")
	-- The embedded libmpv (jellyfin-desktop) renders into a Qt sRGB surface
	-- and tone-maps itself, so HDR output would only wash it out.
	local hdr = (p.gamma == "pq" or p.gamma == "hlg") and not (mp.get_property("vo") or ""):find("libmpv")
	local rate = fps and pick(fps, m, hdr)
	if fps and not rate then
		msg.warn(string.format("no %dx%d mode for %.3f fps, keeping %.2f Hz", m.width, m.height, fps, base.rate))
	end
	local want = {
		rate = rate or base.rate,
		bitdepth = hdr and 10 or base.bitdepth,
		cm = hdr and "hdr" or base.cm,
	}
	if same(now, want) then
		return
	end
	orig = base
	apply(m, want)
	mp.osd_message(string.format("%.2f fps -> %.2f Hz%s", fps or 0, want.rate, hdr and " HDR" or ""), 2)
end

-- An HLG broadcast reported SDR params first and HLG a moment later (likely
-- flagged in an SEI rather than the stream header). Acting on both meant two
-- modesets (50 Hz SDR, then 25 Hz HDR) and Hyprland's "not in 10-bit mode"
-- warning in between.
-- shortcut: fixed 0.5 s settle time, raise it if a file still switches twice
local settle
mp.observe_property("video-params", "native", function(_, p)
	if settle then
		settle:kill()
	end
	if not p then
		restore()
		return
	end
	settle = mp.add_timeout(0.5, switch)
end)

-- Answers "did mpv drop frames or is it the display" after the fact. The
-- counters are gone by end-file and reset on every seek, so they are tracked
-- while playing and summed across resets.
local counters = { "frame-drop-count", "vo-delayed-frame-count", "mistimed-frame-count" }
local stats
mp.register_event("file-loaded", function()
	stats = { file = mp.get_property("filename") }
end)
for _, p in ipairs(counters) do
	mp.observe_property(p, "number", function(_, v)
		if not (stats and v) then
			return
		end
		local s = stats[p] or { base = 0, last = 0 }
		if v < s.last then
			s.base = s.base + s.last
		end
		s.last = v
		stats[p] = s
	end)
end
local function total(p)
	local s = stats[p]
	return s and s.base + s.last or 0
end
mp.register_event("end-file", function()
	if not stats then
		return
	end
	msg.info(string.format(
		"%s: dropped=%d delayed=%d mistimed=%d",
		stats.file or "?",
		total(counters[1]),
		total(counters[2]),
		total(counters[3])
	))
	stats = nil
end)

mp.register_event("shutdown", restore)
