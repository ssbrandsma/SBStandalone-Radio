local file =
	assert(io.open("applet/StandaloneRadio/StandaloneRadioApplet.lua", "r"))
local source = file:read("*a")
file:close()
EVENT_CONSUME, EVENT_UNUSED = "consume", "unused"
EVENT_IR_PRESS = "ir_press"
local actions, calls, listeners = {}, {}, {}
Framework = {
	--- Fake Framework:addActionListener that records the action callback.
	---
	--- Stores the callback by action name and appends it to the listener list
	--- with its absolute priority so the test can replay firmware ordering.
	---@param _ table Framework (unused).
	---@param name string Action name such as "play" or "set_preset_1".
	---@param owner table Listener owner (unused).
	---@param callback function Action handler registered by the applet.
	---@param priority number Listener priority; its absolute value is stored.
	---@return string handle The action name, used as listener handle.
	addActionListener = function(_, name, owner, callback, priority)
		actions[name] = callback
		listeners[#listeners + 1] = {
			name = name,
			callback = callback,
			priority = math.abs(priority),
			order = #listeners + 1,
		}
		return name
	end,
}
local irPress
--- Fake Framework:addListener that captures the applet's raw IR listener.
---
--- Asserts that the applet registers for EVENT_IR_PRESS with a negative
--- (early) priority and keeps the callback for physicalPress tests.
---@param _ table Framework (unused).
---@param mask string Event mask; must be EVENT_IR_PRESS.
---@param callback function IR press handler registered by the applet.
---@param priority number Listener priority; must be negative.
---@return string handle The event mask, used as listener handle.
Framework.addListener = function(_, mask, callback, priority)
	assert(mask == EVENT_IR_PRESS and priority < 0)
	irPress = callback
	return mask
end
--- Fake Framework:getAction that reads the action name from a fake event.
---@param _ table Framework (unused).
---@param event table Fake IR event carrying an `action` field.
---@return string action The event's action name.
Framework.getAction = function(_, event)
	return event.action
end
jiveMain = {
	state = "on",
	--- Fake jiveMain:getSoftPowerState returning the test-controlled state.
	---@param self table Fake jiveMain.
	---@return string state "on" or "off".
	getSoftPowerState = function(self)
		return self.state
	end,
	--- Fake jiveMain:setSoftPowerState that stores the new soft power state.
	---@param self table Fake jiveMain.
	---@param state string New soft power state ("on" or "off").
	setSoftPowerState = function(self, state)
		self.state = state
	end,
}
hasServerMigration = true
ServerMigration = { LOCAL_UUID = "local" }
local server = { id = "local" }
local player = {
	--- Fake Player:isLocal; the test player is always the local player.
	---@return boolean isLocal Always true.
	isLocal = function()
		return true
	end,
	--- Fake Player:getSlimServer returning the shared fake server.
	---
	--- The test flips `server.id` between "local" and "remote" to simulate
	--- ownership by the local Base or a remote server.
	---@return table server Fake server table with an `id` field.
	getSlimServer = function()
		return server
	end,
}
appletManager = {
	--- Fake appletManager:callService that always returns the fake player.
	---@return table player Fake local player.
	callService = function()
		return player
	end,
}
--- No-op stub for the applet's info logger.
_logInfo = function() end
local registration =
	assert(source:find("function enableStandaloneMode(self)", 1, true))
assert(loadstring(source:sub(registration)))()
local stream = { ownsPlayback = false }
for _, name in ipairs({ "play", "pause", "stop" }) do
	--- Fake stream player transport method that counts its invocations.
	---
	--- One closure is created for each of play, pause and stop; each bumps
	--- `calls[name]`.
	---@return boolean ok Always true.
	stream[name] = function()
		calls[name] = (calls[name] or 0) + 1
		return true
	end
end
local applet = {
	streamPlayer = stream,
	--- Stub that reports the applet components as already initialised.
	---@return boolean ok Always true.
	_ensureComponents = function()
		return true
	end,
	--- No-op stub for cancelling a pending station start.
	_cancelPendingPlay = function() end,
}
enableStandaloneMode(applet)
for _, name in ipairs({ "play", "pause", "stop" }) do
	assert(actions[name]() == EVENT_UNUSED and not calls[name], name)
end
stream.ownsPlayback = true
for _, name in ipairs({ "play", "pause", "stop" }) do
	assert(actions[name]() == EVENT_CONSUME and calls[name] == 1, name)
end
stream.ownsPlayback = false
assert(actions.stop() == EVENT_UNUSED and calls.stop == 1)
applet.lastStation = { id = "last" }
--- Fake _playStation that asserts the last station is resumed.
---
--- Counts restarts in `calls.restart`.
---@param _ table Applet (unused).
---@param station table Station requested by the applet.
applet._playStation = function(_, station)
	assert(station == applet.lastStation)
	calls.restart = (calls.restart or 0) + 1
end
jiveMain.state = "off"
server.id = "remote"
assert(
	actions.play() == EVENT_UNUSED
		and not calls.restart
		and jiveMain.state == "off"
)
server.id = "local"
assert(
	actions.play() == EVENT_CONSUME
		and calls.restart == 1
		and jiveMain.state == "on"
)
jiveMain.state = "off"
applet.lastStation = nil
assert(actions.play() == EVENT_UNUSED and jiveMain.state == "off")
-- Firmware sorts global listeners by absolute priority, then newest first.
-- ScreenSavers may initialize after Radio. Its -100 listener wakes the player
-- before forwarding Play, so Radio must run before it to observe standby.
listeners[#listeners + 1] = {
	name = "play",
	priority = 100,
	order = #listeners + 1,
	--- Simulated ScreenSavers Play listener that wakes the player.
	---
	--- Mirrors firmware behaviour: switches soft power on and forwards Play.
	---@return string result Always EVENT_UNUSED.
	callback = function()
		jiveMain:setSoftPowerState("on")
		return EVENT_UNUSED
	end,
}
table.sort(listeners, function(a, b)
	if a.priority == b.priority then
		return a.order > b.order
	end
	return a.priority < b.priority
end)
applet.lastStation = { id = "last" }
jiveMain.state = "off"
local restarted = calls.restart
for _, listener in ipairs(listeners) do
	if listener.name == "play" and listener.callback() == EVENT_CONSUME then
		break
	end
end
assert(
	calls.restart == restarted + 1,
	"standby Play must resume before firmware wakes or translates the action"
)
jiveMain.state = "on"
restarted = calls.restart
assert(
	actions.play() == EVENT_UNUSED and calls.restart == restarted,
	"awake non-owner Play must pass through"
)
applet.lastStation = nil
-- The actual clock's ignoreAllInputExcept converts raw IR within its window
-- and translates Play into Pause, bypassing global Play action listeners.
--- Simulates a physical remote key press through the clock screensaver.
---
--- Offers the raw IR event to the applet first; if unconsumed, Play is
--- translated into Pause after waking the player, as the real clock's
--- ignoreAllInputExcept does.
---@param action string IR action name, for example "play".
---@return string result EVENT_CONSUME or EVENT_UNUSED.
local function physicalPress(action)
	if irPress({ action = action }) == EVENT_CONSUME then
		return EVENT_CONSUME
	end
	if action == "play" then
		jiveMain:setSoftPowerState("on")
		return actions.pause()
	end
	return EVENT_UNUSED
end
applet.lastStation = { id = "last" }
jiveMain.state = "off"
restarted = calls.restart
assert(
	physicalPress("play") == EVENT_CONSUME
		and calls.restart == restarted + 1
		and jiveMain.state == "on",
	"physical standby Play must resume before clock translates IR to Pause"
)
jiveMain.state = "off"
server.id = "remote"
assert(irPress({ action = "play" }) == EVENT_UNUSED and jiveMain.state == "off")
server.id = "local"
applet.lastStation = nil
assert(irPress({ action = "play" }) == EVENT_UNUSED and jiveMain.state == "off")
applet.lastStation = { id = "last" }
jiveMain.state = "on"
assert(
	irPress({ action = "play" }) == EVENT_UNUSED,
	"awake IR must retain normal menu behavior"
)
jiveMain.state = "off"
assert(
	irPress({ action = "create_mix" }) == EVENT_UNUSED,
	"held Play must pass through"
)
assert(
	irPress({ action = "pause" }) == EVENT_UNUSED,
	"physical Pause must pass through"
)
stream.ownsPlayback = true
assert(
	physicalPress("play") == EVENT_CONSUME
		and calls.play == 2
		and jiveMain.state == "on"
)

-- Missing Base must not intercept standby Play or prevent Radio from loading.
stream.ownsPlayback = false
hasServerMigration = false
jiveMain.state = "off"
local resumed = calls.restart
assert(
	actions.play() == EVENT_UNUSED
		and calls.restart == resumed
		and jiveMain.state == "off"
)
local import = assert(
	source:match(
		"(local hasServerMigration, ServerMigration =%s*pcall%([^\n]+)"
	)
)
local optionalImport =
	assert(loadstring(import .. "\nreturn hasServerMigration, ServerMigration"))
setfenv(optionalImport, {
	pcall = pcall,
	--- Fake require that fails as if the optional Base applet is missing.
	require = function()
		error("Base is not installed")
	end,
})
assert(
	optionalImport() == false,
	"Radio must load when optional Base is absent"
)
-- Preset assignment belongs to the current owner; explicit saved selection may claim it.
local assigned, selected = 0, 0
--- Fake _assignPreset that counts preset assignments.
applet._assignPreset = function()
	assigned = assigned + 1
end
applet.presetStore = {
	--- Fake PresetStore:getPreset for an empty preset slot.
	---@return nil preset Always nil (unassigned preset).
	getPreset = function()
		return nil
	end,
}
assert(actions.set_preset_1() == EVENT_UNUSED and assigned == 0)
assert(
	actions.play_preset_1() == EVENT_UNUSED,
	"An unassigned preset must pass through"
)
assert(jiveMain.state == "off", "An unassigned preset must not wake the player")
stream.ownsPlayback = true
assert(actions.set_preset_1() == EVENT_CONSUME and assigned == 1)
stream.ownsPlayback = false
local preset = { id = "preset" }
--- Fake PresetStore:getPreset that returns the test preset station.
---@return table preset The shared `preset` station table.
applet.presetStore.getPreset = function()
	return preset
end
--- Fake _playStation asserting the preset plays after soft power is on.
---
--- Counts preset starts in `selected`.
---@param _ table Applet (unused).
---@param station table Station requested; must be the test preset.
applet._playStation = function(_, station)
	assert(station == preset)
	assert(
		jiveMain.state == "on",
		"Preset must wake soft power before starting playback"
	)
	selected = selected + 1
end
for i = 1, 6 do
	jiveMain.state = "off"
	assert(actions["play_preset_" .. i]() == EVENT_CONSUME and selected == i)
end
jiveMain.state = "on"
assert(actions.play_preset_1() == EVENT_CONSUME and selected == 7)
print("Transport ownership, standby Play and physical IR ordering passed")
