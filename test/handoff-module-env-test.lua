-- Exercise actual imports and hooks in Jive's isolated Lua 5.1 module environment.
local file = assert(io.open("applet/StandaloneRadio/StreamPlayer.lua"))
local source = file:read("*a")
file:close()
local prefix = assert(source:match("^(.-)module%(%...%)"))
local hooks = assert(
	source:match(
		"(function StreamPlayer:_installHooks%b().-)function StreamPlayer:_begin"
	)
)
local stopped, handed = 0, 0
local playback = {
	slimproto = {
		--- Stub slimproto send that the installed hook wraps; reports success.
		---@return boolean ok Always true.
		send = function()
			return true
		end,
	},
	--- No-op stand-in for Playback:_streamHttpHeaders, wrapped by the hooks.
	_streamHttpHeaders = function() end,
	--- No-op stand-in for Playback:_streamDisconnect, wrapped by the hooks.
	_streamDisconnect = function() end,
}
local selected = { playback = playback }
local chooser = { _doConnectPlayer = function() end }
local manager = {
	--- Fake appletManager:loadApplet that returns the chooser stub.
	---@return table chooser Stub with _doConnectPlayer for the hook to wrap.
	loadApplet = function()
		return chooser
	end,
}
local dependencies = {
	["jive.slim.Player"] = {
		--- Fake Player.getLocalPlayer returning the selected stub player.
		---@return table player Stub player carrying playback.
		getLocalPlayer = function()
			return selected
		end,
	},
	string = string,
	math = math,
}
local environment = {
	pairs = pairs,
	pcall = pcall,
	setmetatable = setmetatable,
	tonumber = tonumber,
	tostring = tostring,
	type = type,
	appletManager = manager,
	--- Isolated-environment require resolving names from dependencies.
	---@param name string Module name.
	---@return table module Stub module, or an empty table when unknown.
	require = function(name)
		return dependencies[name] or {}
	end,
	--- Isolated-environment module() that gives the caller a fresh, empty
	--- environment, as Jive's module(...) does.
	module = function()
		setfenv(2, {})
	end,
}
local chunk = assert(
	loadstring(
		prefix
			.. "module(...)\nlocal StreamPlayer={}\n"
			.. hooks
			.. "\nreturn StreamPlayer"
	)
)
setfenv(chunk, environment)
local prototype = chunk("isolated.handoff.fixture")
local player = setmetatable({
	ownsPlayback = true,
	log = {
		--- No-op info logger.
		info = function() end,
		--- Warn logger that fails the test: the chooser hook must be reachable.
		warn = function()
			error("Chooser hook unavailable in isolated module")
		end,
	},
	--- Fake StreamPlayer:stop that counts calls and releases playback
	--- ownership.
	---@param self table Player under test.
	stop = function(self)
		stopped = stopped + 1
		self.ownsPlayback = false
	end,
	callbacks = {
		--- Counts handoff notifications from the chooser hook.
		onHandoff = function()
			handed = handed + 1
		end,
	},
}, { __index = prototype })
player:_installHooks(playback)
playback.slimproto:send({ opcode = "HELO" })
assert(player.ownsPlayback and stopped == 0)
chooser:_doConnectPlayer(selected, {
	--- Fake server getIpPort for the chooser connect call.
	---@return string ip Server address 192.168.1.100.
	---@return integer port Server port 9000.
	getIpPort = function()
		return "192.168.1.100", 9000
	end,
})
assert(not player.ownsPlayback and stopped == 1 and handed == 1)
print("Isolated Lua 5.1 imports and managed chooser handoff passed")
