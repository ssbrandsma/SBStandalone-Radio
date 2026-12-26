-- Exercise native LocalPlayer power-off and the real recovery callbacks.
local file = assert(io.open("applet/StandaloneRadio/StreamPlayer.lua"))
local source = file:read("*a")
file:close()
--- Extracts the source text of one StreamPlayer method.
---
--- Slices StreamPlayer.lua from `function StreamPlayer:<name>(` up to the
--- start of the following method; raises an assertion error when either
--- marker is missing.
---@param name string Method whose source to extract.
---@param nextName string Method that directly follows it in the file.
---@return string source Lua source of the method definition.
local function method(name, nextName)
	local first =
		assert(source:find("function StreamPlayer:" .. name .. "(", 1, true))
	local last = assert(
		source:find(
			"function StreamPlayer:" .. nextName .. "(",
			first + 1,
			true
		)
	)
	return source:sub(first, last - 1)
end
local calls = { resume = 0, stop = 0, power = 0, begin = 0, wake = 0 }
local timers = {}
--- Fake Jive Timer constructor that records each timer in `timers`.
---@param _ number Interval in milliseconds (unused).
---@param callback function Timer callback, kept so tests can fire it.
---@return table timer Fake timer whose stop sets `stopped`.
local Timer = function(_, callback)
	local timer = {
		callback = callback,
		--- No-op fake Timer:start.
		start = function() end,
		--- Fake Timer:stop that marks the timer as stopped.
		---@param self table Fake timer.
		stop = function(self)
			self.stopped = true
		end,
	}
	timers[#timers + 1] = timer
	return timer
end
local playback = {
	stream = {},
	--- No-op original stream header handler, wrapped by the hooks.
	_streamHttpHeaders = function() end,
	--- No-op original stream disconnect handler, wrapped by the hooks.
	_streamDisconnect = function() end,
	slimproto = { send = function() end },
	sentOutputUnderrunEvent = true,
	decodeThreshold = 2048,
}
local localPlayer = {
	playback = playback,
	--- Fake native LocalPlayer:setPower that records its arguments.
	---@param _ table Local player (unused).
	---@param on boolean|nil Requested power state.
	---@param sequence integer|nil Power sequence number.
	---@param serverRequest boolean|nil Whether the server requested it.
	setPower = function(_, on, sequence, serverRequest)
		calls.power = calls.power + 1
		calls.on = on
		calls.sequence = sequence
		calls.serverRequest = serverRequest
	end,
}
local Player = {
	--- Fake Player.getLocalPlayer returning the current fake local player.
	---@return table player The `localPlayer` table.
	getLocalPlayer = function()
		return localPlayer
	end,
}
local decode = {
	--- Fake decode.status reporting an underrun with a full decode buffer.
	---@return table status Decoder status table.
	status = function()
		return { audioState = 2, decodeFull = 10000, bytesReceived = 100 }
	end,
	--- Fake decode.resumeAudio that counts calls in `calls.resume`.
	resumeAudio = function()
		calls.resume = calls.resume + 1
	end,
}
local Framework = {
	--- Fake Framework.wakeup that counts calls in `calls.wake`.
	wakeup = function()
		calls.wake = calls.wake + 1
	end,
}
local prototype = {}
local code = method("_isStandby", "_notifyState")
	.. method("_powerKeepaliveTick", "_startWatchdog")
	.. method("_audioRecoveryTick", "_watchdogTick")
	.. method("_watchdogTick", "_cancelReconnect")
	.. method("_cancelReconnect", "_stopPlayback")
	.. method("_scheduleReconnect", "_handleDisconnect")
	.. method("_handleDisconnect", "_finishRedirectProbe")
	.. method("_installHooks", "_begin")
	.. method("stop", "stopConnecting")
	.. method("play", "getCurrentStation")
	.. method("ownershipReleaseHooks", "ownershipGranted")
	.. method("ownershipGranted", "createOwnership")
assert(
	(loadstring or load)(
		"local StreamPlayer,Player,decode,Framework,Timer,localPlayback=...;"
			.. "local DECODE_UNDERRUN=2;local WATCHDOG_STALL_POLLS=2;local reconnectDelays={2000};"
			.. "local UrlTransport={isHttps=function() return false end};"
			.. code
	)
)(prototype, Player, decode, Framework, Timer, function()
	return playback
end)
local station = { id = "last-radio", url = "http://example.org/live" }
local player = setmetatable({
	generation = 1,
	stationGeneration = 1,
	retryIndex = 1,
	ownsPlayback = true,
	playbackActive = true,
	desiredStation = station,
	lastStation = station,
	log = { info = function() end, warn = function() end },
	--- No-op stub for resetting the stall watchdog.
	_resetWatchdog = function() end,
	--- Fake _resetAudioRecovery that clears the underrun-recovered flag.
	---@param self table Player under test.
	_resetAudioRecovery = function(self)
		self.audioUnderrunRecovered = false
	end,
	--- Fake _stopPlayback that counts stops and drops the native stream.
	_stopPlayback = function()
		calls.stop = calls.stop + 1
		playback.stream = nil
	end,
	--- Fake _notifyState that stores the latest state on the player.
	---@param self table Player under test.
	---@param _ table Station (unused).
	---@param state string New playback state.
	_notifyState = function(self, _, state)
		self.state = state
	end,
	--- Fake _begin that counts stream starts in `calls.begin`.
	_begin = function()
		calls.begin = calls.begin + 1
	end,
	--- Fake StreamPlayer:start asserting the last station is resumed.
	---
	--- Counts starts in `calls.begin`.
	---@param _ table Player (unused).
	---@param value table Station to start; must be `station`.
	---@return boolean ok Always true.
	start = function(_, value)
		assert(value == station)
		calls.begin = calls.begin + 1
		return true
	end,
}, { __index = prototype })
player:_installHooks(playback)
local wrappedPower = localPlayer.setPower
player:_installHooks(playback)
assert(localPlayer.setPower == wrappedPower, "Power hooks must not stack")
player:_scheduleReconnect(station, player.generation)
local retry = assert(player.reconnectTimer)
local generation = player.generation
player.pendingStation = station
player.playlistResolver = {
	--- Fake cancelPlaylist asserting the generation was already invalidated.
	cancelPlaylist = function()
		assert(
			not player:_isCurrent(generation, station),
			"Cancellation callbacks must already belong to an invalidated generation"
		)
	end,
}
localPlayer:setPower(false, 7, true)
assert(
	not player.ownsPlayback
		and not player.playbackActive
		and player.desiredStation == nil,
	"Power-off must stop radio intent, not merely pause the native decoder"
)
assert(
	player.lastStation == station
		and player.state == "STOPPED"
		and calls.stop == 1
)
assert(
	retry.stopped and not player.reconnectTimer and not player.pendingStation
)
assert(
	calls.power == 1
		and calls.on == false
		and calls.sequence == 7
		and calls.serverRequest == true,
	"Preserve native power arguments and server-request semantics"
)
-- Simulate many minutes of standby and callbacks already queued at power-off.
for tick = 1, 600 do
	player:_audioRecoveryTick()
	player:_watchdogTick()
	player:_powerKeepaliveTick()
end
retry.callback()
player:_handleDisconnect(2, false)
playback:_streamHttpHeaders(
	"HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\n\r\n"
)
assert(
	calls.resume == 0 and calls.begin == 0 and calls.wake == 0 and #timers == 1,
	"Standby recovery, stale retry/disconnect/headers must never restart audio"
)
localPlayer:setPower(true)
assert(calls.begin == 0, "Power on alone must not restart radio")
assert(
	player:play() and calls.begin == 1,
	"Explicit Play must still resume the last station"
)
localPlayer:setPower(false)
assert(calls.stop == 1, "Non-owner power changes must retain stock behavior")
print(
	"Standby power-off cancels radio recovery and stale callbacks; explicit Play resumes saved station"
)

-- Opt-in ownership must release the power hook together with decoder hooks.
-- A queued retired wrapper may still forward native power, but cannot stop Radio.
--- Creates a fake OwnershipHooks registry.
---
--- record() remembers each wrapped field with its original and wrapper;
--- restore() asserts every wrapper is still installed and puts the
--- originals back.
---@return table registry Registry with record and restore methods.
local function registry()
	local r = { records = {} }
	--- Records a hooked field so it can be restored later.
	---@param target table Table whose field was wrapped.
	---@param key string Field name.
	---@param original any Value before wrapping; target[key] is the wrapper.
	---@return boolean ok Always true.
	function r:record(target, key, original)
		self.records[#self.records + 1] = {
			target = target,
			key = key,
			original = original,
			wrapper = target[key],
		}
		return true
	end
	--- Restores all recorded fields after asserting wrappers are intact.
	---@return boolean ok Always true.
	function r:restore()
		for _, v in ipairs(self.records) do
			assert(v.target[v.key] == v.wrapper)
		end
		for _, v in ipairs(self.records) do
			v.target[v.key] = v.original
		end
		return true
	end
	return r
end
--- Module loader for the fake OwnershipHooks module.
---@return table OwnershipHooks Module whose `new` is registry().
package.preload["applets.StandaloneBase.OwnershipHooks"] = function()
	return { new = registry }
end
playback = {
	--- No-op original stream header handler, wrapped by the hooks.
	_streamHttpHeaders = function() end,
	--- No-op original stream disconnect handler, wrapped by the hooks.
	_streamDisconnect = function() end,
	slimproto = { send = function() end },
}
--- Fake native setPower that records its arguments in `calls`.
---@param _ table Local player (unused).
---@param on boolean|nil Requested power state.
---@param sequence integer|nil Power sequence number.
---@param serverRequest boolean|nil Whether the server requested it.
local nativePower = function(_, on, sequence, serverRequest)
	calls.power = calls.power + 1
	calls.on = on
	calls.sequence = sequence
	calls.serverRequest = serverRequest
end
localPlayer = { playback = playback, setPower = nativePower }
local gate = {
	epoch = 1,
	allowed = true,
	--- Fake ownership gate check controlled by the test.
	---@param self table Gate.
	---@return boolean allowed Current value of `allowed`.
	canStart = function(self)
		return self.allowed
	end,
}
player.ownership = gate
player.ownershipHooks = registry()
player.hookedPlayback = nil
player.ownsPlayback = true
player.desiredStation = station
player:_installHooks(playback)
local ownedPower = localPlayer.setPower
player:_installHooks(playback)
assert(localPlayer.setPower == ownedPower, "Owned power hook must not stack")
local stopped = calls.stop
localPlayer:setPower(false, 9, true)
assert(
	calls.stop == stopped + 1
		and calls.sequence == 9
		and calls.serverRequest == true
)
assert(player:ownershipReleaseHooks())
assert(
	localPlayer.setPower == nativePower and player.hookedPlayback == nil,
	"Ownership release must restore the original local-player power method"
)
player.ownsPlayback = true
gate.epoch = 2
stopped = calls.stop
ownedPower(localPlayer, false, 10, true)
assert(
	calls.stop == stopped and calls.sequence == 10,
	"Retired power hook may only forward native behavior"
)
player:_installHooks(playback)
assert(
	localPlayer.setPower ~= nativePower,
	"New ownership may reinstall the released power hook"
)
gate.allowed = false
stopped = calls.stop
localPlayer:setPower(false, 11, true)
assert(
	calls.stop == stopped and calls.sequence == 11,
	"Revoked power hook must leave playback alone"
)
assert(player:ownershipReleaseHooks() and localPlayer.setPower == nativePower)
print(
	"Ownership power hook restoration, reinstallation and retired callback isolation passed"
)

-- Granting decoder ownership retains selection without creating recovery intent.
--- No-op stub so ownershipGranted does not start the watchdog.
player._startWatchdog = function() end
--- No-op stub so ownershipGranted does not start audio recovery.
player._startAudioRecovery = function() end
--- No-op stub so ownershipGranted does not start the power keepalive.
player._startPowerKeepalive = function() end
player.ownershipStation = station
player.desiredStation = station
player:ownershipGranted()
assert(
	player.lastStation == station and player.desiredStation == nil,
	"An ownership grant must wait for explicit Play before enabling recovery"
)
