-- Native syntax requires Jive's bitwise operators; this suite uses Lua 5.4.
local f = assert(io.open("applet/StandaloneRadio/StreamPlayer.lua"))
local source = f:read("*a")
f:close()
StreamPlayer = {}
--- Extracts the source text of one StreamPlayer method.
---
--- Slices StreamPlayer.lua from `function StreamPlayer:<name>(` up to the
--- start of the following method so it can be loaded in isolation. Raises
--- an assertion error when either marker is missing.
---@param name string Method whose source to extract.
---@param nextName string Method that directly follows it in the file.
---@return string source Lua source of the method definition.
local function method(name, nextName)
	local begin =
		assert(source:find("function StreamPlayer:" .. name .. "(", 1, true))
	local finish = assert(
		source:find(
			"function StreamPlayer:" .. nextName .. "(",
			begin + 1,
			true
		)
	)
	return source:sub(begin, finish - 1)
end
local calls = {}
local states = {}
local decoderStatus =
	{ audioState = 0, decodeState = 0, decodeFull = 100, elapsed = 4000 }
decode = {
	--- Fake decode.status returning the shared, test-mutated decoder status.
	---@return table status Decoder status table (audioState, decodeState, ...).
	status = function()
		return decoderStatus
	end,
	--- Fake decode.pauseAudio that counts calls in `calls.pause`.
	pauseAudio = function()
		calls.pause = (calls.pause or 0) + 1
	end,
	--- Fake decode.resumeAudio that counts calls in `calls.resume`.
	resumeAudio = function()
		calls.resume = (calls.resume or 0) + 1
	end,
}
--- Fake Jive Timer constructor returning a timer with no-op start/stop.
---@return table timer Inert timer object.
local function timer()
	return { start = function() end, stop = function() end }
end
assert(
	load(
		"local DECODE_UNDERRUN=2;local WATCHDOG_STALL_POLLS=2;local reconnectDelays={2000};local Timer=...;local UrlTransport={isHttps=function() return false end};local localPlayback=function() return {stream=true} end;local decode=decode;local StreamPlayer=StreamPlayer;"
			.. method("_isStandby", "_isCurrent")
			.. method("_audioRecoveryTick", "_watchdogTick")
			.. method("_watchdogTick", "_cancelReconnect")
			.. method("_installHooks", "_begin")
			.. method("_scheduleReconnect", "_handleDisconnect")
			.. method("_handleDisconnect", "_finishRedirectProbe")
			.. method("stop", "stopConnecting")
			.. method("pause", "play")
			.. method("play", "getCurrentStation")
	)
)(timer)
local player = setmetatable({
	generation = 1,
	stationGeneration = 1,
	retryIndex = 1,
	--- Stub reporting that every generation check is current.
	---@return boolean current Always true.
	_isCurrent = function()
		return true
	end,
	ownsPlayback = true,
	playbackActive = true,
	log = { info = function() end, warn = function() end },
	callbacks = {
		--- Fake onPosition callback that records the reported position.
		---@param value number Playback position in milliseconds.
		onPosition = function(value)
			calls.position = value
		end,
	},
	--- No-op stub for resetting the stall watchdog.
	_resetWatchdog = function() end,
	--- No-op stub for resetting the audio recovery state.
	_resetAudioRecovery = function() end,
	--- Fake _cancelReconnect that clears the pending reconnect timer.
	---@param self table Player under test.
	_cancelReconnect = function(self)
		self.reconnectTimer = nil
	end,
	--- Fake _stopPlayback that counts calls in `calls.stop`.
	_stopPlayback = function()
		calls.stop = (calls.stop or 0) + 1
	end,
	--- Fake _notifyState that appends each reported state to `states`.
	---@param self table Player under test.
	---@param station table Station the state refers to (unused).
	---@param state string New playback state, e.g. "PAUSED" or "FAILED".
	_notifyState = function(self, station, state)
		states[#states + 1] = state
	end,
}, { __index = StreamPlayer })
local ep = { id = "episode", episode = true, url = "https://example.org/a.mp3" }
player.desiredStation = ep
player.lastStation = ep
player:pause()
assert(player.paused and calls.pause == 1 and states[#states] == "PAUSED")
player:_audioRecoveryTick()
assert(not calls.position)
player:play()
assert(not player.paused and calls.resume == 1 and states[#states] == "PLAYING")
player:_audioRecoveryTick()
assert(calls.position == 4000 and ep.position_ms == 4000)
player:_handleDisconnect(0, false)
assert(player.episodeEOF and player.playbackActive and not calls.stop)
player:_watchdogTick()
assert(not player.reconnectTimer, "network EOF must not restart finite audio")
player:_handleDisconnect(2, false)
assert(
	not player.playbackActive
		and states[#states] == "FAILED"
		and not player.ownsPlayback
)
player.playbackActive = true
player.ownsPlayback = true
player:_scheduleReconnect(ep, player.generation)
assert(not player.reconnectTimer and states[#states] == "FAILED")
player.playbackActive = true
player.ownsPlayback = true
decoderStatus.decodeState = 4
player:_audioRecoveryTick()
assert(states[#states] == "FAILED")
-- Run the real native callback adapter: network FIN and decoder completion
-- must not discard buffered audio; only output completion stops the episode.
local playback = {
	--- No-op stand-in for the firmware's stream HTTP header hook.
	_streamHttpHeaders = function() end,
	--- No-op stand-in for the firmware's stream disconnect hook.
	_streamDisconnect = function() end,
	slimproto = {
		--- Fake slimproto send that accepts every message.
		---@return boolean ok Always true.
		send = function()
			return true
		end,
	},
}
Player = {
	--- Fake Player.getLocalPlayer exposing the fake playback object.
	---@return table player Table whose `playback` is the fake playback.
	getLocalPlayer = function()
		return { playback = playback }
	end,
}
player.desiredStation = ep
player.lastStation = ep
player.playbackActive = true
player.ownsPlayback = true
player:_installHooks(playback)
local stops = calls.stop
playback:_streamDisconnect(0, false)
assert(calls.stop == stops and player.episodeEOF)
playback.slimproto:send({ opcode = "STAT", event = "STMd" })
assert(calls.stop == stops)
playback.slimproto:send({ opcode = "STAT", event = "STMu" })
assert(calls.stop == stops + 1 and states[#states] == "STOPPED")
playback.slimproto:send({ opcode = "STAT", event = "STMu" })
assert(calls.stop == stops + 1)
-- Live-radio disconnections retain their existing reconnect policy.
player.desiredStation = { id = "live", url = "http://example.org/live" }
player.lastStation = player.desiredStation
player.ownsPlayback = true
player:_handleDisconnect(2, false)
assert(player.reconnectTimer and states[#states] == "RECONNECTING")
print(
	"Finite episode pause/resume, decoder position, FIN/draining, terminal errors, no restart loop and live-radio reconnect regression passed"
)
