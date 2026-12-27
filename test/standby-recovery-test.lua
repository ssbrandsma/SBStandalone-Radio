-- Real StreamPlayer recovery methods, controlled firmware/timer boundaries.
local path = standby_source_path or "applet/StandaloneRadio/StreamPlayer.lua"
local f = assert(io.open(path))
local source = f:read("*a")
f:close()
--- Extracts the source text of one StreamPlayer method.
---
--- Slices from `function StreamPlayer:<name>(` to the next top-level
--- StreamPlayer method (or end of file); asserts that the method exists.
---@param name string Method whose source to extract.
---@return string source Lua source of the method definition.
local function method(name)
	local first = assert(
		source:find("function StreamPlayer:" .. name .. "(", 1, true),
		name
	)
	local last = source:find("\nfunction StreamPlayer:", first + 1, true)
	return source:sub(first, last and last - 1 or #source)
end
local power = "on"
local wake, resume, stops, begins = 0, 0, 0, 0
local timers = {}
jiveMain = {
	--- Fake jiveMain:getSoftPowerState driven by the test's `power` value.
	---
	--- Raises an error when `power` is "error" to simulate a failed read.
	---@return string state "on" or "off".
	getSoftPowerState = function()
		if power == "error" then
			error("power unavailable")
		end
		return power
	end,
}
Framework = {
	--- Fake Framework.wakeup that counts keepalive wakeups in `wake`.
	wakeup = function()
		wake = wake + 1
	end,
}
decode = {
	--- Fake decode.status reporting an underrun with buffered data.
	---@return table status Decoder status table.
	status = function()
		return { audioState = 2, decodeFull = 4096, bytesReceivedL = 200 }
	end,
	--- Fake decode.resumeAudio that counts calls in `resume`.
	resumeAudio = function()
		resume = resume + 1
	end,
}
--- Fake Jive Timer constructor that records each timer in `timers`.
---@param delay number Interval in milliseconds (unused).
---@param callback function Timer callback, kept so tests can fire it.
---@param once boolean|nil One-shot flag (unused).
---@return table timer Fake timer whose stop sets `stopped`.
Timer = function(delay, callback, once)
	local t = {
		callback = callback,
		stopped = false,
		--- No-op fake Timer:start.
		start = function() end,
		--- Fake Timer:stop that marks the timer as stopped.
		---@param self table Fake timer.
		stop = function(self)
			self.stopped = true
		end,
	}
	timers[#timers + 1] = t
	return t
end
StreamPlayer = {}
local code =
	"local StreamPlayer=StreamPlayer;local jiveMain=jiveMain;local Framework=Framework;local decode=decode;local Timer=Timer;local DECODE_UNDERRUN=2;local WATCHDOG_STALL_POLLS=2;local reconnectDelays={2000};local localPlayback=function() return {stream=true} end;"
for _, name in ipairs({
	"_isStandby",
	"_standbyFence",
	"_isCurrent",
	"_powerKeepaliveTick",
	"_audioRecoveryTick",
	"_watchdogTick",
	"_cancelReconnect",
	"_scheduleReconnect",
	"stop",
}) do
	code = code .. method(name) .. "\n"
end
assert(load(code))()
local station = { id = "valid-station" }
--- Creates a StreamPlayer instance in the playing, owning state.
---
--- Uses the extracted real methods via __index and fakes for helpers that
--- are not under test; stops and begins are counted globally.
---@return table player Fresh player playing `station`.
local function player()
	return setmetatable({
		generation = 1,
		stationGeneration = 1,
		retryIndex = 1,
		desiredStation = station,
		lastStation = station,
		ownsPlayback = true,
		playbackActive = true,
		watchdogBytes = 200,
		watchdogStalls = 1,
		log = { info = function() end, warn = function() end },
		callbacks = {},
		--- Fake _resetWatchdog that clears the stall counter.
		---@param self table Player under test.
		_resetWatchdog = function(self)
			self.watchdogStalls = 0
		end,
		--- No-op stub for resetting the audio recovery state.
		_resetAudioRecovery = function() end,
		--- No-op stub for state notifications.
		_notifyState = function() end,
		--- Fake _stopPlayback that counts calls in `stops`.
		_stopPlayback = function()
			stops = stops + 1
		end,
		--- Fake _begin that counts stream starts in `begins`.
		_begin = function()
			begins = begins + 1
		end,
	}, { __index = StreamPlayer })
end

-- Normal playback still maintains power and can recover a real network stall.
local p = player()
p:_powerKeepaliveTick()
assert(wake == 1)
p:_watchdogTick()
assert(p.reconnectTimer and #timers == 1)
local pending = p.reconnectTimer
power = "off"
pending.callback()
assert(begins == 0)
-- Sleep cancels all old intent; repeated clocks/timers cannot emit sound.
local before = p.generation
for _ = 1, 20 do
	p:_audioRecoveryTick()
	p:_watchdogTick()
	p:_powerKeepaliveTick()
end
assert(stops == 1 and resume == 0 and wake == 1 and begins == 0)
assert(
	not p.desiredStation
		and not p.pendingStation
		and not p.playbackActive
		and not p.reconnectTimer
)
assert(p.generation > before and p.lastStation == station)
-- Late DNS/probe completion must fail its generation/power predicate.
assert(not p:_isCurrent(before, station))
local generation = p.generation
p:_audioRecoveryTick()
assert(p.generation == generation)
-- Waking the screen is not an implicit Play.
power = "on"
p:_watchdogTick()
p:_powerKeepaliveTick()
assert(begins == 0 and wake == 1)
-- Standby must not stop another app's decoder after Radio handed it off.
power = "off"
local foreign = player()
foreign.ownsPlayback = false
foreign:_watchdogTick()
assert(stops == 1)
-- A failed firmware power-state read is conservative.
power = "error"
local broken = player()
broken:_audioRecoveryTick()
assert(stops == 2 and resume == 0)
print(
	"Standby cancels recovery/queued reconnects, rejects late callbacks and never wakes audio"
)
