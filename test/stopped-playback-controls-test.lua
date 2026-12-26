-- Exercise the registered controls with the real stop/pause/play and handoff hooks.
--- Reads a whole file as text; raises an assertion error if it is missing.
---@param path string File path relative to the repository root.
---@return string source File contents.
local function read(path)
	local file = assert(io.open(path, "r"))
	local source = file:read("*a")
	file:close()
	return source
end
local appletSource = read("applet/StandaloneRadio/StandaloneRadioApplet.lua")
local source = read("applet/StandaloneRadio/StreamPlayer.lua")
local hooks = assert(
	source:match(
		"(function StreamPlayer:_installHooks%b().-)function StreamPlayer:_begin"
	)
)
local stop = assert(
	source:match(
		"(function StreamPlayer:stop%b().-)function StreamPlayer:stopConnecting"
	)
)
local transport = assert(
	source:match(
		"(function StreamPlayer:pause%b().-)function StreamPlayer:getCurrentStation"
	)
)
StreamPlayer = {}
assert(loadstring(hooks .. stop .. transport))()

EVENT_CONSUME, EVENT_UNUSED, EVENT_IR_PRESS = "consume", "unused", "ir"
local actions, calls = {}, { start = 0, stop = 0, resume = 0 }
Framework = {
	--- Fake Framework:addActionListener that records callbacks by action name.
	---@param _ table Framework (unused).
	---@param name string Action name such as "play" or "stop".
	---@param owner table Listener owner (unused).
	---@param callback function Action handler registered by the applet.
	---@return string handle The action name.
	addActionListener = function(_, name, owner, callback)
		actions[name] = callback
		return name
	end,
	--- Fake Framework:addListener that accepts the IR listener.
	---@return string handle Always "ir".
	addListener = function()
		return "ir"
	end,
}
jiveMain = {
	state = "on",
	--- Fake jiveMain:getSoftPowerState returning the test-controlled state.
	---@param self table Fake jiveMain.
	---@return string state "on" or "off".
	getSoftPowerState = function(self)
		return self.state
	end,
	--- Fake jiveMain:setSoftPowerState that stores the new state.
	---@param self table Fake jiveMain.
	---@param state string New soft power state ("on" or "off").
	setSoftPowerState = function(self, state)
		self.state = state
	end,
}
hasServerMigration = true
ServerMigration = { LOCAL_UUID = "base" }
local base = {
	id = "base",
	--- Fake SlimServer:getIpPort for the local Base server.
	---@return string ip "127.0.0.1".
	---@return integer port 9000.
	getIpPort = function()
		return "127.0.0.1", 9000
	end,
}
local external = {
	id = "external",
	--- Fake SlimServer:getIpPort for an external LMS.
	---@return string ip "192.168.1.10".
	---@return integer port 9000.
	getIpPort = function()
		return "192.168.1.10", 9000
	end,
}
local server = base
local playback = {
	--- Fake original strm handler that counts native LMS stream commands.
	_strm = function()
		calls.native = (calls.native or 0) + 1
	end,
	--- No-op original stream header handler, wrapped by the hooks.
	_streamHttpHeaders = function() end,
	--- No-op original stream disconnect handler, wrapped by the hooks.
	_streamDisconnect = function() end,
	slimproto = { send = function() end },
}
local localPlayer = {
	playback = playback,
	--- Fake Player:isLocal; this is the local player.
	---@return boolean isLocal Always true.
	isLocal = function()
		return true
	end,
	--- Fake Player:getSlimServer returning the currently connected server.
	---@return table server Current value of `server` (Base or external).
	getSlimServer = function()
		return server
	end,
}
local selected = localPlayer
local chooser = {
	--- Fake ChooseMusicSource:_doConnectPlayer that switches `server`.
	---@param _ table Chooser (unused).
	---@param player table Player being connected (unused).
	---@param target table Server the player connects to.
	_doConnectPlayer = function(_, player, target)
		server = target
	end,
}
Player = {
	--- Fake Player.getLocalPlayer returning the local fake player.
	---@return table player The `localPlayer` table.
	getLocalPlayer = function()
		return localPlayer
	end,
}
appletManager = {
	--- Fake appletManager:callService returning the selected player.
	---@return table|nil player Current value of `selected`.
	callService = function()
		return selected
	end,
	--- Fake appletManager:loadApplet that only knows ChooseMusicSource.
	---@param _ table appletManager (unused).
	---@param name string Applet name.
	---@return table|nil applet The fake chooser, or nil for other names.
	loadApplet = function(_, name)
		if name == "ChooseMusicSource" then
			return chooser
		end
	end,
}
decode = {
	--- Fake decode.pauseAudio that counts calls in `calls.pause`.
	pauseAudio = function()
		calls.pause = (calls.pause or 0) + 1
	end,
	--- Fake decode.resumeAudio that counts calls in `calls.resume`.
	resumeAudio = function()
		calls.resume = calls.resume + 1
	end,
}
--- No-op stub for the applet's info logger.
_logInfo = function() end
local station = { id = "remembered" }
local stream = setmetatable({
	generation = 0,
	stationGeneration = 0,
	lastStation = station,
	ownsPlayback = false,
	state = "STOPPED",
	callbacks = {},
	log = { info = function() end, warn = function() end },
	--- No-op stub for cancelling a reconnect.
	_cancelReconnect = function() end,
	--- No-op stub for resetting the stall watchdog.
	_resetWatchdog = function() end,
	--- No-op stub for resetting the audio recovery state.
	_resetAudioRecovery = function() end,
	--- Fake _stopPlayback that counts calls in `calls.stop`.
	_stopPlayback = function()
		calls.stop = calls.stop + 1
	end,
	--- Fake _notifyState that stores the latest state on the stream.
	---@param self table Stream player under test.
	---@param _ table Station (unused).
	---@param state string New playback state.
	_notifyState = function(self, _, state)
		self.state = state
	end,
	--- Fake StreamPlayer:start that puts the stream in the owning, playing
	--- state.
	---
	--- Asserts the remembered station is used, counts starts, clears
	--- resumeAfterStop and sets desiredStation and playbackActive.
	---@param self table Stream player under test.
	---@param value table Station to start; must be `station`.
	---@return boolean ok Always true.
	start = function(self, value)
		assert(value == station)
		calls.start = calls.start + 1
		self.ownsPlayback = true
		self.resumeAfterStop = false
		self.desiredStation = value
		self.playbackActive = true
		return true
	end,
}, { __index = StreamPlayer })
local applet = {
	streamPlayer = stream,
	lastStation = station,
	--- Stub that reports the applet components as already initialised.
	---@return boolean ok Always true.
	_ensureComponents = function()
		return true
	end,
	--- No-op stub for cancelling a pending station start.
	_cancelPendingPlay = function() end,
	--- Fake _playStation that starts the station on the fake stream.
	---@param _ table Applet (unused).
	---@param value table Station to play.
	_playStation = function(_, value)
		stream:start(value)
	end,
}
local registration =
	assert(appletSource:find("function enableStandaloneMode(self)", 1, true))
assert(loadstring(appletSource:sub(registration)))()
enableStandaloneMode(applet)
stream:_installHooks(playback)

-- A remembered station alone must not steal an awake local Base player's controls.
assert(actions.play() == EVENT_UNUSED and calls.start == 0)
assert(actions.stop() == EVENT_UNUSED and not stream.resumeAfterStop)
for _, action in ipairs({ "stop", "pause" }) do
	stream:start(station)
	assert(
		actions[action]() == EVENT_CONSUME and not stream.ownsPlayback,
		action .. " must stop the live Radio stream"
	)
	local starts = calls.start
	assert(
		actions.play() == EVENT_CONSUME
			and calls.start == starts + 1
			and stream.ownsPlayback,
		"Awake "
			.. action
			.. " -> Play must restart the remembered live station"
	)
end

-- Podcast Pause remains an in-place decoder resume, never a restart from zero.
station.episode = true
stream.paused = false
local starts = calls.start
assert(
	actions.pause() == EVENT_CONSUME and stream.ownsPlayback and stream.paused
)
assert(
	actions.play() == EVENT_CONSUME
		and calls.resume == 1
		and calls.start == starts
		and not stream.paused
)
station.episode = nil

-- Every selected-player and server guard still applies after a Radio stop.
actions.stop()
for _, other in ipairs({
	{
		--- Fake Player:isLocal for a remote (non-local) selected player.
		---@return boolean isLocal Always false.
		isLocal = function()
			return false
		end,
	},
	{
		--- Fake Player:isLocal for a local player on an external server.
		---@return boolean isLocal Always true.
		isLocal = function()
			return true
		end,
		--- Fake Player:getSlimServer returning the external LMS.
		---@return table server The `external` fake server.
		getSlimServer = function()
			return external
		end,
	},
	{
		--- Fake Player:isLocal for a local player without a server.
		---@return boolean isLocal Always true.
		isLocal = function()
			return true
		end,
		--- Fake Player:getSlimServer for a disconnected player.
		---@return nil server Always nil.
		getSlimServer = function()
			return nil
		end,
	},
}) do
	selected = other
	assert(actions.play() == EVENT_UNUSED and calls.start == starts)
end
selected = nil
assert(actions.play() == EVENT_UNUSED)
selected = localPlayer
hasServerMigration = false
assert(actions.play() == EVENT_UNUSED)
hasServerMigration = true

-- An explicit handoff after Stop revokes resume, even though Radio is no longer owner.
chooser:_doConnectPlayer(localPlayer, external)
assert(not stream.resumeAfterStop and actions.play() == EVENT_UNUSED)
chooser:_doConnectPlayer(localPlayer, base)
assert(
	actions.play() == EVENT_UNUSED,
	"Returning to Base must not revive a stale stopped-owner permission"
)

-- Another native stream can start on the same Base; its Play must pass through.
stream:start(station)
actions.stop()
playback:_strm({ command = "t" })
assert(stream.resumeAfterStop, "Keepalive traffic is not a new playback owner")
playback:_strm({ command = "s" })
assert(
	not stream.resumeAfterStop
		and actions.play() == EVENT_UNUSED
		and calls.native == 2
)

-- A terminal error is distinct from an explicit Stop.
stream:start(station)
stream:stop("FAILED")
assert(not stream.resumeAfterStop and actions.play() == EVENT_UNUSED)

-- Waking the clock first still allows Play after a Radio-owned power-off stop.
stream:start(station)
actions.stop()
jiveMain.state = "on"
starts = calls.start
assert(actions.play() == EVENT_CONSUME and calls.start == starts + 1)
print(
	"Awake Stop/Pause -> Play, podcast resume, source handoff and native-owner guards passed"
)
