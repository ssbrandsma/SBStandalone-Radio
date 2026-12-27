-- Starting physical radio audio must select its actual LocalPlayer for LMS UI.
local file = assert(io.open("applet/StandaloneRadio/StreamPlayer.lua"))
local source = file:read("*a")
file:close()
local localPlayback =
	assert(source:match("(local function localPlayback%b().-)function new"))
local begin = assert(
	source:match(
		"(function StreamPlayer:_begin%b().-)function StreamPlayer:start"
	)
)
local actual = { playback = {} }
local orphan = { id = "00:04:20:2a:56:81" }
local current, localPlayer, selections = orphan, actual, 0
local Player = {
	--- Fake Player.getLocalPlayer returning the controllable local player.
	---@return table|nil player localPlayer, or nil when the decoder is missing.
	getLocalPlayer = function()
		return localPlayer
	end,
	--- Fake Player.getCurrentPlayer returning the currently selected player.
	---@return table player Current selection.
	getCurrentPlayer = function()
		return current
	end,
	--- Fake Player:setCurrentPlayer that records the selection and counts it.
	---@param _ table Player class (unused).
	---@param player table Player to select.
	setCurrentPlayer = function(_, player)
		current = player
		selections = selections + 1
	end,
}
local prototype = {
	--- Reports that no standby fence is active.
	---@return boolean fenced Always false.
	_standbyFence = function()
		return false
	end,
}
assert(loadstring("local Player,StreamPlayer=...; " .. localPlayback .. begin))(
	Player,
	prototype
)
local instance = setmetatable({
	generation = 0,
	stationGeneration = 0,
	callbacks = { onSelected = function() end },
	log = { info = function() end, warn = function() end },
	--- No-op reconnect cancellation.
	_cancelReconnect = function() end,
	--- No-op watchdog reset.
	_resetWatchdog = function() end,
	--- No-op audio recovery reset.
	_resetAudioRecovery = function() end,
	--- Asserts hooks are installed on the actual LocalPlayer playback.
	---@param _ table Player under test (unused).
	---@param playback table Playback object to hook.
	_installHooks = function(_, playback)
		assert(playback == actual.playback)
	end,
	--- No-op state notification.
	_notifyState = function() end,
	--- No-op redirect resolution; the test stops before streaming starts.
	_resolveStreamRedirect = function() end,
}, { __index = prototype })
instance.resumeAfterStop = true
assert(instance:_begin({ id = "npo-radio-2" }, false))
assert(
	not instance.resumeAfterStop,
	"A new Radio start must clear stopped-owner permission"
)
assert(current == actual and selections == 1)
assert(instance:_begin({ id = "another-station" }, false))
assert(current == actual and selections == 1, "Do not reselect the same player")
current = orphan
assert(instance:_begin({ id = "npo-radio-2" }, true))
assert(
	current == orphan and selections == 1,
	"A background recovery is not a player-selection action"
)
localPlayer = nil
assert(instance:_begin({ id = "npo-radio-2" }, false) == false)
assert(
	current == orphan and selections == 1,
	"No player selection on unavailable local decoder"
)
print(
	"Explicit station start selects local player; background recovery preserves selection"
)
