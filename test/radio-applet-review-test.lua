-- Load the complete applet module through Jive's module() semantics: the
-- applet env inherits jive.Applet, whose loop MetaClass has no __index, so
-- unlocalized base functions are nil exactly as on the device.
local actions, pending, started, fetched = {}, {}, {}, 0
local nowPlayingOptions, streamOptions, currentPlayer, userStation
--- Replaces a module with a fixed value for the next require.
---
--- Clears any cached copy in package.loaded and installs a preload loader.
---@param name string Module name, e.g. "jive.ui.Label".
---@param value any Value require(name) should return.
local function stub(name, value)
	package.loaded[name] = nil
	--- Preload loader returning the stubbed module value.
	---@return any module The value passed to stub().
	package.preload[name] = function()
		return value
	end
end
--- Creates an inert fake Jive widget whose methods all do nothing.
---@return table widget Fake widget/window/timer object.
local function widget()
	return {
		--- No-op fake Widget:addWidget.
		addWidget = function() end,
		--- No-op fake Window:show.
		show = function() end,
		--- No-op fake Window:hide.
		hide = function() end,
		--- No-op fake Timer:start.
		start = function() end,
		--- No-op fake Timer:stop.
		stop = function() end,
		--- No-op fake Widget:addListener.
		addListener = function() end,
		--- No-op fake SimpleMenu:setComparator.
		setComparator = function() end,
	}
end
local factory = setmetatable({}, {
	--- Constructor metamethod shared by the fake jive.ui widget classes.
	---@return table widget A new inert fake widget.
	__call = function()
		return widget()
	end,
})
stub("loop.simple", {
	--- Fake loop.simple class() that makes M inherit from super via __index.
	---@param M table Class table being defined.
	---@param super table Base class.
	---@return table class M with its metatable set.
	class = function(M, super)
		return setmetatable(M, { __index = super })
	end,
})
stub("jive.Applet", setmetatable({}, { __call = function() end }))
stub("jive.ui.Framework", {
	--- Fake Framework:constants that defines the event constants on a module.
	---@param M table Module environment that receives the EVENT_* names.
	constants = function(M)
		M.EVENT_UNUSED, M.EVENT_CONSUME, M.EVENT_WINDOW_POP =
			"unused", "consume", "pop"
		M.EVENT_WINDOW_ACTIVE, M.EVENT_WINDOW_INACTIVE, M.EVENT_IR_PRESS =
			"active", "inactive", "ir"
	end,
	--- Fake Framework:addActionListener that records callbacks by action name.
	---@param _ table Framework (unused).
	---@param name string Action name such as "stop" or "pause".
	---@param _ table Listener owner (unused).
	---@param callback function Action handler registered by the applet.
	---@return string handle The action name.
	addActionListener = function(_, name, _, callback)
		actions[name] = callback
		return name
	end,
	--- Fake Framework:addListener that accepts the IR listener.
	---@return string handle Always "ir".
	addListener = function()
		return "ir"
	end,
	--- Fake Framework:getAction that never maps an event to an action.
	getAction = function() end,
})
for _, name in ipairs({
	"Group",
	"Keyboard",
	"Label",
	"Popup",
	"SimpleMenu",
	"Textinput",
	"Timer",
}) do
	stub("jive.ui." .. name, factory)
end
stub(
	"jive.ui.Window",
	setmetatable({ transitionPushLeft = "push" }, {
		--- Fake Window constructor returning an inert widget.
		---@return table window A new inert fake widget.
		__call = function()
			return widget()
		end,
	})
)
stub("jive.utils.log", {
	--- Fake jive.utils.log logger factory returning silent loggers.
	---@return table logger Logger with no-op info, warn and debug.
	logger = function()
		return {
			--- No-op info log method.
			info = function() end,
			--- No-op warn log method.
			warn = function() end,
			--- No-op debug log method.
			debug = function() end,
		}
	end,
})
--- Fake OpmlClient.new whose resolutions are queued, not performed.
---@return table client Client with resolveStation and cancelPlaylist.
local function client()
	return {
		--- Queues a resolution request in `pending` for complete() to finish.
		---
		--- Records the client's current generation so cancelled requests can be
		--- detected later.
		---@param self table Fake client.
		---@param station table Station to resolve.
		---@param callback fun(station: table) Receives the resolved station
		---   copy.
		resolveStation = function(self, station, callback)
			pending[#pending + 1] = {
				client = self,
				station = station,
				callback = callback,
				generation = self.generation or 0,
			}
		end,
		--- Invalidates queued resolutions by bumping the client generation.
		---@param self table Fake client.
		cancelPlaylist = function(self)
			self.generation = (self.generation or 0) + 1
		end,
	}
end
--- Reports whether a URL's path ends in .m3u, .m3u8 or .pls.
---
--- Mirrors OpmlClient.isPlaylistUrl; query and fragment are ignored and
--- the comparison is case-insensitive.
---@param url string|nil URL to inspect.
---@return boolean playlist True when the path names a playlist file.
local isPlaylistUrl = function(url)
	local path = string.match(string.lower(tostring(url or "")), "^[^?#]+")
		or ""
	return string.match(path, "%.m3u8?$") ~= nil
		or string.match(path, "%.pls$") ~= nil
end
stub(
	"applets.StandaloneRadio.OpmlClient",
	{ new = client, isPlaylistUrl = isPlaylistUrl }
)
stub("applets.StandaloneRadio.OpmlProviders", {
	--- Fake OpmlProviders.get returning no providers.
	---@return table providers Empty list.
	get = function()
		return {}
	end,
})
stub("applets.StandaloneRadio.LogoCache", {
	--- Fake LogoCache.new returning a cache whose ensure does nothing.
	---@return table cache Inert logo cache.
	new = function()
		return { ensure = function() end }
	end,
})
stub("applets.StandaloneRadio.NativeNowPlaying", {
	--- Fake NativeNowPlaying.new returning an inert now-playing client.
	---@return table nowPlaying Object with no-op request and shutdown.
	new = function()
		return { request = function() end, shutdown = function() end }
	end,
})
stub("applets.StandaloneRadio.HttpsProxyStatus", {
	--- Fake HttpsProxyStatus.new returning a checker that does nothing.
	---@return table status Object with a no-op check.
	new = function()
		return { check = function() end }
	end,
})
stub("applets.StandaloneRadio.Countries", {})
stub("applets.StandaloneRadio.OpmlNavigator", {})
stub("applets.StandaloneRadio.Stations", {
	--- Fake Stations.displayName using the station name, else its id.
	---@param station table Station table.
	---@return string name Display name.
	displayName = function(station)
		return station.name or station.id
	end,
})
stub("applets.StandaloneRadio.PresetStore", {
	--- Fake PresetStore.new returning an empty preset store.
	---@return table store Store with no last station and no presets.
	new = function()
		return {
			--- Fake PresetStore:getLastStation with nothing remembered.
			---@return nil station Always nil.
			getLastStation = function()
				return nil
			end,
			--- No-op fake PresetStore:rememberStation.
			rememberStation = function() end,
			--- Fake PresetStore:getPreset with every slot empty.
			---@return nil preset Always nil.
			getPreset = function()
				return nil
			end,
			--- No-op fake PresetStore:updateLogo.
			updateLogo = function() end,
		}
	end,
})
stub("applets.StandaloneRadio.RadioBrowser", {
	--- Fake RadioBrowser.new returning a client with no-op recordClick.
	---@return table browser Inert Radio Browser client.
	new = function()
		return { recordClick = function() end }
	end,
})
stub("applets.StandaloneRadio.TrackArtwork", {
	--- Fake TrackArtwork.new returning an inert artwork lookup.
	---@return table artwork Object with no-op reset and lookup.
	new = function()
		return { reset = function() end, lookup = function() end }
	end,
})
stub("applets.StandaloneRadio.UserStations", {
	--- Fake UserStations.new whose resolve returns the test's `userStation`.
	---@return table stations Fake user station store.
	new = function()
		return {
			--- Fake UserStations:resolve returning the test-controlled user
			--- station.
			---@return table|nil station Current value of `userStation`.
			resolve = function()
				return userStation
			end,
		}
	end,
})
stub("applets.StandaloneRadio.StandaloneBaseNowPlaying", {
	--- Fake StandaloneBaseNowPlaying.new that captures its options.
	---
	--- Stores the options in `nowPlayingOptions` so tests can fire onPublished.
	---@param options table Options passed by the applet, including callbacks.
	---@return table client Client whose methods are all no-ops.
	new = function(options)
		nowPlayingOptions = options
		local client = {}
		for _, name in ipairs({
			"activate",
			"updateState",
			"updateStation",
			"release",
			"updateMetadata",
		}) do
			--- No-op StandaloneBaseNowPlaying client method.
			client[name] = function() end
		end
		return client
	end,
})
local stream = {
	ownsPlayback = false,
	stationGeneration = 1,
	--- Fake StreamPlayer:start that records each started station.
	---@param _ table Stream player (unused).
	---@param station table Station the applet starts.
	start = function(_, station)
		started[#started + 1] = station
	end,
	--- No-op fake StreamPlayer:stop.
	stop = function() end,
	--- No-op fake StreamPlayer:pause.
	pause = function() end,
	--- No-op fake StreamPlayer:play.
	play = function() end,
}
stub("applets.StandaloneRadio.StreamPlayer", {
	--- Fake StreamPlayer.new that captures options and returns `stream`.
	---@param options table Options including the applet's callbacks.
	---@return table player The shared fake stream player.
	new = function(options)
		streamOptions = options
		return stream
	end,
})
stub("jive.ui.Icon", function()
	return {}
end)
stub("jive.slim.SlimServer", {
	--- Fake SlimServer.getCurrentServer whose fetchArtwork counts calls.
	---@return table server Fake server object.
	getCurrentServer = function()
		return {
			--- Fake SlimServer:fetchArtwork that increments `fetched`.
			fetchArtwork = function()
				fetched = fetched + 1
			end,
		}
	end,
})
appletManager = {
	--- Fake appletManager:callService returning the test's current player.
	---@return table|nil player Current value of `currentPlayer`.
	callService = function()
		return currentPlayer
	end,
}
jiveMain = {
	--- Fake jiveMain:getSoftPowerState; the player is always awake.
	---@return string state Always "on".
	getSoftPowerState = function()
		return "on"
	end,
	--- No-op fake jiveMain:setSoftPowerState.
	setSoftPowerState = function() end,
}

local M = require("applets.StandaloneRadio.StandaloneRadioApplet")
local settings = {}
local applet = setmetatable({
	--- Fake Applet:getSettings returning the shared settings table.
	---@return table settings In-memory settings.
	getSettings = function()
		return settings
	end,
	--- No-op fake Applet:setSettings.
	setSettings = function() end,
	--- No-op fake Applet:storeSettings.
	storeSettings = function() end,
	--- Fake Applet:string that returns the localisation token unchanged.
	---@param _ table Applet (unused).
	---@param token string Localisation token.
	---@return string text The token itself.
	string = function(_, token)
		return token
	end,
}, { __index = M })
assert(applet:_ensureComponents())
applet:enableStandaloneMode()
--- Completes a queued resolution with a resolved stream URL.
---
--- Does nothing when the request's client was cancelled after queuing;
--- otherwise invokes the callback with a copy of the station whose url is
--- replaced and requiresResolution cleared.
---@param index integer Position of the request in `pending`.
---@param url string Resolved stream URL.
local function complete(index, url)
	local request = assert(pending[index], "no pending resolution")
	if (request.client.generation or 0) ~= request.generation then
		return
	end
	local copy = {}
	for key, value in pairs(request.station) do
		copy[key] = value
	end
	copy.url = url
	copy.requiresResolution = false
	request.callback(copy)
end

local failures = {}
--- Runs one named regression case and prints PASS or FAIL.
---
--- Resets `pending` and `started`, runs the case under pcall and records
--- failing case names in `failures`.
---@param name string Case label.
---@param run function Case body; fails by raising an error.
local function check(name, run)
	pending, started = {}, {}
	local ok, err = pcall(run)
	print(
		(ok and "PASS " or "FAIL ")
			.. name
			.. (ok and "" or (": " .. tostring(err)))
	)
	if not ok then
		failures[#failures + 1] = name
	end
end

check("P-01 a user playlist preset resolves once and starts", function()
	userStation = {
		id = "u1",
		source = "user",
		type = "station",
		name = "User",
		url = "http://example.com/live.pls",
	}
	applet:_playStation({ id = "u1", source = "user", preset = 1 })
	assert(#pending == 1)
	complete(1, "http://example.com/live.mp3")
	assert(#pending == 1, "resolved user station was re-resolved")
	assert(
		#started == 1
			and started[1].url == "http://example.com/live.mp3"
			and started[1].preset == 1
	)
end)

check("P-02 a staged player is not staged again", function()
	currentPlayer = {
		isOnStage = false,
		staged = 0,
		--- Fake Player:onStage that counts stagings and marks the player
		--- staged.
		---@param self table Fake current player.
		onStage = function(self)
			self.staged = self.staged + 1
			self.isOnStage = true
		end,
	}
	nowPlayingOptions.onPublished(1)
	nowPlayingOptions.onPublished(2)
	assert(currentPlayer.staged == 1, "duplicate onStage subscriptions")
end)

check("P-07 Stop, Pause and library handoff cancel a pending start", function()
	local station = {
		id = "t",
		source = "tunein",
		provider = "tunein",
		requiresResolution = true,
		url = "http://example.com/resolver",
	}
	for _, cancel in ipairs({
		function()
			return actions.stop()
		end,
		function()
			return actions.pause()
		end,
		function()
			streamOptions.callbacks.onCancelPending()
		end,
		function()
			streamOptions.callbacks.onHandoff()
		end,
	}) do
		pending, started = {}, {}
		applet:_playStation(station)
		cancel()
		complete(1, "http://example.com/live.mp3")
		assert(#started == 0, "cancelled selection started playback")
	end
	pending, started = {}, {}
	applet:_playStation(station)
	complete(1, "http://example.com/live.mp3")
	assert(#started == 1)
end)

check(
	"P-08 a connected transport copy does not replace the selection",
	function()
		local selected = { id = "lb", url = "http://lb.example/stream" }
		streamOptions.callbacks.onSelected(selected, 1)
		streamOptions.callbacks.onConnected(
			{ id = "lb", url = "http://edge.example/stream?token=x" },
			1
		)
		assert(
			applet.lastStation == selected,
			"resume would use the transient URL"
		)
	end
)

check("P-10 custom station icons are created", function()
	assert(
		applet:_customItemIcon({ remoteLogo = "http://example.com/logo.png" }),
		"require is not visible to the applet"
	)
	assert(fetched == 1)
end)

check("preset saved popup keeps its default duration", function()
	local shown
	local saved = {}
	for _, key in ipairs({
		"_ensureComponents",
		"streamPlayer",
		"presetStore",
		"logoCache",
		"string",
		"_refreshMenu",
		"_showPopup",
	}) do
		saved[key] = applet[key]
	end
	--- Stub that reports the applet's components as ready.
	---@return boolean ready Always true.
	applet._ensureComponents = function()
		return true
	end
	applet.streamPlayer = {
		--- Stub that returns a fixed current station.
		---@return table station Station with id, name and url.
		getCurrentStation = function()
			return { id = "p", name = "P", url = "http://example.com/p" }
		end,
	}
	applet.presetStore = {
		--- Stub that accepts every preset assignment.
		---@return boolean saved Always true.
		assign = function()
			return true
		end,
		--- Stub that ignores logo updates.
		updateLogo = function() end,
	}
	applet.logoCache = {
		--- Stub that never fetches a logo.
		ensure = function() end,
	}
	--- Stub localisation returning the preset-saved template.
	---@return string text Template with a %d placeholder.
	applet.string = function()
		return "Saved to preset %d"
	end
	--- Stub that ignores menu refreshes.
	applet._refreshMenu = function() end
	--- Records the popup text and duration instead of showing a popup.
	---@param _ table The applet (unused).
	---@param text string Popup text.
	---@param duration number|nil Display time in milliseconds.
	applet._showPopup = function(_, text, duration)
		shown = { text = text, duration = duration }
	end
	local ok, err = pcall(applet._assignPreset, applet, 3)
	for key, value in pairs(saved) do
		applet[key] = value
	end
	assert(ok, err)
	assert(
		shown and shown.text == "Saved to preset 3",
		tostring(shown and shown.text)
	)
	assert(
		shown.duration == nil,
		"popup duration was " .. tostring(shown.duration)
	)
end)

assert(#failures == 0, "failed: " .. table.concat(failures, ", "))
print("Applet review regressions passed")
