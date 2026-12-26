-- Exercise the actual playback hooks with a minimal Jive/decoder fixture.
local f = assert(io.open("applet/StandaloneRadio/StreamPlayer.lua"))
local source = f:read("*a")
f:close()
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
StreamPlayer = {}
Stream = { icyMetaInterval = function() end }
UrlTransport = {}
assert((loadstring or load)(hooks .. stop))()
local sent, stops, handed, metadataStops, cancel = {}, 0, 0, 0, 0
local proto = {
	serverip = "127.0.0.1",
	--- Fake slimproto send that records every packet that gets through.
	---
	--- The real hooks wrap this function; anything they suppress never
	--- reaches `sent`.
	---@param _ table Slimproto connection (unused).
	---@param packet table Slimproto packet with an opcode.
	---@param force boolean|nil Force flag passed by the caller.
	---@return string result Always "sent".
	send = function(_, packet, force)
		sent[#sent + 1] = { packet = packet, force = force }
		return "sent"
	end,
}
local playback = {
	slimproto = proto,
	--- No-op original stream header handler, wrapped by the hooks.
	_streamHttpHeaders = function() end,
	--- No-op original stream disconnect handler, wrapped by the hooks.
	_streamDisconnect = function() end,
}
local gain, commands = 0, 0
--- Fake original audg handler that applies the left channel gain.
---@param _ table Playback (unused).
---@param data table audg packet; `gainL` is stored in `gain`.
playback._audg = function(_, data)
	gain = data.gainL
end
for _, name in ipairs({ "_strm", "_cont", "_aude" }) do
	--- Fake original strm/cont/aude handler that counts LMS commands.
	playback[name] = function()
		commands = commands + 1
	end
end
local selected = {
	playback = playback,
	--- Fake Player:isConnected; the local player is always connected.
	---@return boolean connected Always true.
	isConnected = function()
		return true
	end,
}
local external = {
	--- Fake SlimServer:getIpPort for an external LMS.
	---@return string ip "192.168.1.10".
	---@return integer port 9000.
	getIpPort = function()
		return "192.168.1.10", 9000
	end,
	--- Fake SlimServer:isPasswordProtected; the external LMS is open.
	---@return boolean protected Always false.
	isPasswordProtected = function()
		return false
	end,
	--- Fake SlimServer:getVersion for the external LMS.
	---@return string version "7.9".
	getVersion = function()
		return "7.9"
	end,
	--- Fake SlimServer:isCompatible; the external LMS is compatible.
	---@return boolean compatible Always true.
	isCompatible = function()
		return true
	end,
}
local loopback = {
	--- Fake SlimServer:getIpPort for the loopback (local Base) server.
	---@return string ip "127.0.0.1".
	---@return integer port 9000.
	getIpPort = function()
		return "127.0.0.1", 9000
	end,
}
--- Fake Player:getSlimServer returning the external LMS.
---@return table server The `external` fake server.
selected.getSlimServer = function()
	return external
end
Player = {
	--- Fake Player.getLocalPlayer returning the selected fake player.
	---@return table player The `selected` fake player.
	getLocalPlayer = function()
		return selected
	end,
}
local connections = 0
local chooser = {
	--- Original ChooseMusicSource:_doConnectPlayer that counts connections.
	_doConnectPlayer = function()
		connections = connections + 1
	end,
	--- No-op original ChooseMusicSource:selectServer.
	selectServer = function() end,
}
local originalConnect, originalSelect =
	chooser._doConnectPlayer, chooser.selectServer
-- require and the managed applet can be different objects. Jive loadfile also
-- replaces methods when a freed applet is reopened, even with a surviving module.
local decoy =
	{ _doConnectPlayer = originalConnect, selectServer = originalSelect }
--- Module loader returning a decoy ChooseMusicSource applet.
---
--- The decoy must stay unpatched: only the instance returned by
--- appletManager:loadApplet is the managed chooser.
---@return table applet The `decoy` table.
package.preload["applets.ChooseMusicSource.ChooseMusicSourceApplet"] = function()
	return decoy
end
appletManager = {
	--- Fake appletManager:loadApplet returning the current chooser instance.
	---@param _ table appletManager (unused).
	---@param name string Applet name.
	---@return table|string applet `chooser` for ChooseMusicSource, otherwise
	---   the string "another-applet".
	loadApplet = function(_, name)
		if name == "ChooseMusicSource" then
			return chooser
		end
		return "another-applet"
	end,
}
local station = { id = "station" }
local player = setmetatable({
	ownsPlayback = true,
	generation = 1,
	desiredStation = station,
	lastStation = station,
	playbackActive = true,
	pendingStation = station,
	currentMetadata = "track",
	hlsMetadata = {
		--- Fake HlsMetadata:stop that counts stops in `metadataStops`.
		stop = function()
			metadataStops = metadataStops + 1
		end,
	},
	playlistResolver = {
		--- Fake playlist resolver cancel that counts calls in `cancel`.
		cancelPlaylist = function()
			cancel = cancel + 1
		end,
	},
	callbacks = {
		--- Fake onHandoff callback that counts handoffs in `handed`.
		onHandoff = function()
			handed = handed + 1
		end,
	},
	log = { info = function() end },
	--- Fake _cancelReconnect that clears the pending reconnect timer.
	---@param self table Player under test.
	_cancelReconnect = function(self)
		self.reconnectTimer = nil
	end,
	--- No-op stub for resetting the stall watchdog.
	_resetWatchdog = function() end,
	--- No-op stub for resetting the audio recovery state.
	_resetAudioRecovery = function() end,
	--- Fake _stopPlayback that counts calls in `stops`.
	_stopPlayback = function()
		stops = stops + 1
	end,
	--- Fake _notifyState asserting that a handoff reports STOPPED.
	---@param _ table Player (unused).
	---@param _ table Station (unused).
	---@param state string Reported playback state.
	_notifyState = function(_, _, state)
		assert(state == "STOPPED")
	end,
}, { __index = StreamPlayer })
player:_installHooks(playback)
player:_installHooks(playback) -- Hook installation must be idempotent.
assert(
	decoy._doConnectPlayer == originalConnect,
	"Only the managed chooser must be patched"
)
for reopen = 1, 3 do
	chooser._doConnectPlayer = originalConnect
	chooser.selectServer = originalSelect
	assert(appletManager:loadApplet("ChooseMusicSource") == chooser)
	local wrapped = chooser._doConnectPlayer
	appletManager:loadApplet("ChooseMusicSource")
	assert(
		chooser._doConnectPlayer == wrapped,
		"Cached loads must not stack hooks"
	)
	assert(appletManager:loadApplet("Unrelated") == "another-applet")
	assert(
		player.ownsPlayback and stops == 0,
		"Opening a chooser is not a switch"
	)
end
local tracedHeaders, tracedClose
player.streamTrace = {
	--- Fake stream trace header hook that records the parsed response.
	---@param _ table Trace (unused).
	---@param status integer HTTP status code.
	---@param headers table<string, string> Parsed response headers.
	headers = function(_, status, headers)
		tracedHeaders = { status, headers }
	end,
	--- Fake stream trace finish hook that records the close reason.
	---@param _ table Trace (unused).
	---@param reason string Disconnect reason.
	---@param bytes integer|string Byte count, or "unknown".
	finish = function(_, reason, bytes)
		tracedClose = { reason, bytes }
	end,
}
--- No-op _handleDisconnect so the trace check has no side effects.
player._handleDisconnect = function() end
-- Keep the playback-state callbacks out of this header-only trace check.
player.intentionalStop = true
playback:_streamHttpHeaders(
	"HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\n\r\n"
)
assert(
	tracedHeaders[1] == 200 and tracedHeaders[2]["Content-Type"] == "audio/mpeg"
)
playback:_streamDisconnect("timeout", false)
assert(tracedClose[1] == "timeout" and tracedClose[2] == "unknown")
player.intentionalStop = false
assert(proto:send({ opcode = "HELO" }, true) == "sent")
assert(player.ownsPlayback and stops == 0 and handed == 0)
assert(proto:send({ opcode = "STAT" }) == "sent")
proto:send({ opcode = "RESP" })
assert(#sent == 2, "Standalone stream packets remain suppressed")
proto.serverip = "192.168.1.10"
local helo = { opcode = "HELO" }
assert(proto:send(helo, true) == "sent")
assert(sent[3].packet == helo and sent[3].force == true)
-- Failed reconnects and successful reconnects have identical ownership rules.
for elapsed = 13, 13 * 38, 13 do
	proto:send({ opcode = "HELO", reconnect = true }, true)
	proto:send({ opcode = "STAT" })
	playback:_audg({ gainL = 10 })
	playback:_strm({ command = "s" })
	playback:_strm({ command = "q" })
	playback:_cont({})
	playback:_aude({})
	assert(
		player.ownsPlayback
			and player.playbackActive
			and stops == 0
			and handed == 0
	)
	assert(
		player.generation == 1
			and player.desiredStation == station
			and commands == 0
			and gain == 0
	)
end
playback:_audg({ gainL = 42 }, true) -- stock physical/controller setVolume path
assert(gain == 42)
chooser:_doConnectPlayer(selected, loopback)
assert(player.ownsPlayback and stops == 0)
chooser:_doConnectPlayer({ playback = {} }, external) -- unrelated player
assert(player.ownsPlayback and stops == 0)
chooser:_doConnectPlayer(selected, external)
assert(not player.ownsPlayback and not player.playbackActive)
assert(player.desiredStation == nil and player.pendingStation == nil)
assert(player.lastStation == station and player.generation == 2)
assert(stops == 1 and handed == 1 and metadataStops == 1 and cancel == 1)
assert(
	proto:send({ opcode = "RESP" }) == "sent",
	"External LMS packets must resume"
)
proto:send({ opcode = "HELO" }, true)
assert(stops == 1 and handed == 1, "Reconnect must not repeat the handoff")
playback:_audg({ gainL = 99 })
playback:_strm({ command = "s" })
assert(
	gain == 99 and commands == 1,
	"Normal LMS gain and playback resume after handoff"
)
-- Starting Standalone again reinstates isolation without stacking handlers.
player.ownsPlayback = true
player.playbackActive = true
playback:_audg({ gainL = 5 })
assert(gain == 99)
chooser:selectServer(external) -- already connected early-return path
assert(stops == 2 and handed == 2)
chooser:_doConnectPlayer(selected, external)
assert(stops == 2 and handed == 2)
-- Fully freed/recreated instance, not just overwritten class methods.
chooser = { _doConnectPlayer = originalConnect, selectServer = originalSelect }
appletManager:loadApplet("ChooseMusicSource")
player.ownsPlayback = true
player.playbackActive = true
proto:send({ opcode = "HELO" }, true)
assert(player.ownsPlayback and stops == 2)
chooser:_doConnectPlayer(selected, external)
assert(stops == 3 and handed == 3 and not player.ownsPlayback)
print("server-handoff-tests-ok")
