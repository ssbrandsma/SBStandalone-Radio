local assert, io, ipairs, os, pairs, pcall, tostring =
	assert, io, ipairs, os, pairs, pcall, tostring
local require = require

local oo = require("loop.simple")
local table = require("table")
local string = require("string")

local Applet = require("jive.Applet")
local Framework = require("jive.ui.Framework")
local Group = require("jive.ui.Group")
local Keyboard = require("jive.ui.Keyboard")
local Label = require("jive.ui.Label")
local Popup = require("jive.ui.Popup")
local SimpleMenu = require("jive.ui.SimpleMenu")
local Textinput = require("jive.ui.Textinput")
local Timer = require("jive.ui.Timer")
local Window = require("jive.ui.Window")

local LogoCache = require("applets.StandaloneRadio.LogoCache")
local NativeNowPlaying = require("applets.StandaloneRadio.NativeNowPlaying")
local HttpsProxyStatus = require("applets.StandaloneRadio.HttpsProxyStatus")
local Countries = require("applets.StandaloneRadio.Countries")
local PresetStore = require("applets.StandaloneRadio.PresetStore")
local RadioBrowser = require("applets.StandaloneRadio.RadioBrowser")
local OpmlNavigator = require("applets.StandaloneRadio.OpmlNavigator")
local OpmlClient = require("applets.StandaloneRadio.OpmlClient")
local OpmlProviders = require("applets.StandaloneRadio.OpmlProviders")
local Stations = require("applets.StandaloneRadio.Stations")
local StreamPlayer = require("applets.StandaloneRadio.StreamPlayer")
local StandaloneBaseNowPlaying =
	require("applets.StandaloneRadio.StandaloneBaseNowPlaying")
local TrackArtwork = require("applets.StandaloneRadio.TrackArtwork")
local UserStations = require("applets.StandaloneRadio.UserStations")
local UrlTransport = require("applets.StandaloneRadio.UrlTransport")

local log = require("jive.utils.log").logger("StandaloneRadio")
local appletManager = appletManager
local jiveMain = jiveMain
-- Base is optional; only its identified local player may resume stopped Radio.
local hasServerMigration, ServerMigration =
	pcall(require, "applets.StandaloneBase.ServerMigration")

local AUTOTEST_MARKER = "/tmp/standalone-radio-autotest"
local DEFAULT_COUNTRY_CODE = "NL"
local POPULAR_LIMIT = 100
local ALL_STATIONS_PAGE_SIZE = 100
local SEARCH_RESULT_LIMIT = 250

module(..., Framework.constants)
oo.class(_M, Applet)

--- Logs an info message prefixed with "StandaloneRadio: ".
---
---@param ... any Message parts passed to the applet logger.
local function _logInfo(...)
	log:info("StandaloneRadio: ", ...)
end

--- Lazily builds the applet's collaborators on first use.
---
--- Creates the preset store, Radio Browser, user stations, HTTPS proxy
--- status, logo cache, OPML clients (radiofeeds, TuneIn), track artwork,
--- StandaloneBase Now Playing publisher, native Now Playing navigator and
--- the StreamPlayer with its UI callbacks. Idempotent: returns at once when
--- the stream player already exists.
---
---@param self table The applet instance.
---@return boolean ready Always true once the components exist.
function _ensureComponents(self)
	if self.streamPlayer then
		return true
	end

	local settings = self:getSettings() or {}
	self:setSettings(settings)
	if self._entry then
		self._entry.settings = settings
	end
	self.presetStore = PresetStore.new({
		applet = self,
		log = log,
		settings = settings,
	})
	self.radioBrowser = RadioBrowser.new({
		log = log,
	})
	self.userStations = UserStations.new({ log = log })
	self.httpsProxyStatus = HttpsProxyStatus.new({
		log = log,
		--- Shows the "HTTPS proxy required" popup for 4.5 seconds.
		onUnavailable = function()
			self:_showPopup(
				self:string("STANDALONE_RADIO_HTTPS_PROXY_REQUIRED"),
				4500
			)
		end,
	})
	self.logoCache = LogoCache.new({
		applet = self,
		log = log,
		httpsProxyStatus = self.httpsProxyStatus,
	})
	self.lastStation = self.presetStore:getLastStation()
	self.radioFeeds = OpmlClient.new({
		log = log,
		httpsProxyStatus = self.httpsProxyStatus,
		provider = OpmlProviders.get("radiofeeds"),
	})
	self.opmlClients = {
		radiofeeds = self.radioFeeds,
		tunein = OpmlClient.new({
			log = log,
			httpsProxyStatus = self.httpsProxyStatus,
			provider = OpmlProviders.get(
				"tunein",
				{ partnerId = settings.tuneInPartnerId }
			),
		}),
	}
	self.trackArtwork = TrackArtwork.new({
		log = log,
		--- Forwards a found track artwork URL to the Now Playing publisher.
		---
		---@param station table Station the artwork was looked up for.
		---@param streamTitle string ICY stream title used for the lookup.
		---@param url string Artwork image URL.
		---@param stationGeneration integer Station generation of the lookup.
		onArtworkUrl = function(station, streamTitle, url, stationGeneration)
			if self.baseNowPlaying then
				self.baseNowPlaying:updateTrackArtwork(
					url,
					station,
					stationGeneration,
					streamTitle
				)
			end
		end,
	})
	self.baseNowPlaying = StandaloneBaseNowPlaying.new({
		log = log,
		debug = settings.nowPlayingDebug == true,
		--- Reports whether the stream player currently owns playback.
		---
		---@return boolean|nil owner True when the radio owns playback.
		isPlaybackOwner = function()
			return self.streamPlayer and self.streamPlayer.ownsPlayback == true
		end,
		--- Stages the current Player and opens native Now Playing.
		---
		--- Calls Player:onStage once (it is not idempotent) so the Player
		--- subscribes to playerstatus, then requests navigation for the
		--- published generation.
		---
		---@param stationGeneration integer Generation that was published.
		onPublished = function(stationGeneration)
			-- A source can start after the local LMS bootstrap completed while
			-- stopped. Ensure the current Player is staged so it subscribes to
			-- playerstatus before the stock Now Playing menu checks playlist size.
			local player = appletManager:callService("getCurrentPlayer")
			-- Stock onStage is not idempotent: each call adds Comet subscriptions.
			if player and player.onStage and not player.isOnStage then
				player:onStage()
			end
			self.nativeNowPlaying:request(stationGeneration)
		end,
	})
	self.nativeNowPlaying = NativeNowPlaying.new({
		appletManager = appletManager,
		framework = Framework,
		--- Creates a Jive Timer for the native Now Playing retry logic.
		---
		---@param delay integer Delay in milliseconds.
		---@param callback function Function run when the timer fires.
		---@param once boolean True for a one-shot timer.
		---@return table timer New (not yet started) Jive Timer.
		timerFactory = function(delay, callback, once)
			return Timer(delay, callback, once)
		end,
		transition = Window.transitionPushLeft,
		log = log,
		--- Returns the stream player's current station generation.
		---
		---@return integer|nil generation Current generation, or nil before the
		---  stream player exists.
		getGeneration = function()
			return self.streamPlayer and self.streamPlayer.stationGeneration
				or nil
		end,
	})
	self.streamPlayer = StreamPlayer.new({
		log = log,
		lastStation = self.lastStation,
		httpsProxyStatus = self.httpsProxyStatus,
		callbacks = {
			--- Cancels a station selection still resolving its playlist.
			onCancelPending = function()
				self:_cancelPendingPlay()
			end,
			--- Tears down radio UI state when playback goes to another source.
			---
			--- Cancels pending resolution, stops Now Playing navigation, resets
			--- the artwork lookup and releases the StandaloneBase Now Playing
			--- entry.
			onHandoff = function()
				self:_cancelPendingPlay()
				self.nativeNowPlaying:shutdown()
				self.trackArtwork:reset(nil)
				self.baseNowPlaying:release()
			end,
			--- Forwards timed (HLS ID3) metadata to the Now Playing publisher.
			---
			---@param event table Timed metadata event from the stream player.
			---@param station table Station the event belongs to.
			---@param stationGeneration integer Generation of that station.
			onTimedMetadata = function(event, station, stationGeneration)
				self.baseNowPlaying:updateTimedMetadata(
					event,
					station,
					stationGeneration
				)
			end,
			--- Forwards the playback position to the Now Playing publisher.
			---
			---@param position number Playback position reported by the player.
			---@param station table Station currently playing.
			---@param stationGeneration integer Generation of that station.
			onPosition = function(position, station, stationGeneration)
				self.baseNowPlaying:updatePosition(
					position,
					station,
					stationGeneration
				)
			end,
			--- Publishes a playback state change and refreshes the applet menu.
			---
			---@param station table Station whose state changed.
			---@param state string New stream player state.
			---@param show any Display hint from the player (unused here).
			---@param stationGeneration integer Generation of that station.
			onState = function(station, state, show, stationGeneration)
				self.baseNowPlaying:updateState(
					state,
					station,
					stationGeneration
				)
				self:_refreshMenu()
			end,
			--- Publishes a new stream title and starts a track artwork lookup.
			---
			--- Artwork is looked up only for live (non-episode) stations that
			--- are not from radiofeeds.
			---
			---@param title string Stream title (ICY StreamTitle).
			---@param station table Station the title belongs to.
			---@param stationGeneration integer Generation of that station.
			onMetadata = function(title, station, stationGeneration)
				self.baseNowPlaying:updateMetadata(
					title,
					station,
					stationGeneration
				)
				if
					station
					and not station.episode
					and station.source ~= "radiofeeds"
				then
					self.trackArtwork:lookup(station, title, stationGeneration)
				end
			end,
			--- Records a newly selected station.
			---
			--- Resets artwork, activates Now Playing, remembers the station
			--- (and preset number) in settings and the preset store, stores
			--- settings and refreshes the menu.
			---
			---@param station table The selected station.
			---@param stationGeneration integer Generation assigned to it.
			onSelected = function(station, stationGeneration)
				self.lastStation = station
				self.trackArtwork:reset(station)
				self.baseNowPlaying:activate(station, stationGeneration)
				settings.lastStationId = station.id
				self.presetStore:rememberStation(station)
				if station.preset then
					settings.lastPreset = station.preset
				end
				self:storeSettings()
				self:_refreshMenu()
			end,
			--- Updates Now Playing with the connected station.
			---
			--- Also refreshes the applet menu.
			---
			---@param station table Station as connected.
			---@param stationGeneration integer Generation of that station.
			onConnected = function(station, stationGeneration)
				self.baseNowPlaying:updateStation(station, stationGeneration)
				self:_refreshMenu()
			end,
		},
	})
	return true
end

--- Initialises the applet by building its components.
---
---@param self table The applet instance.
function init(self)
	self:_ensureComponents()
end

-- The applet is deliberately retained so its global hardware listeners stay
-- active from boot until SqueezePlay exits.
--- Handles an applet free request by refusing it.
---
--- Stops native Now Playing navigation and closes the active OPML
--- navigator, but keeps the applet loaded so its hardware listeners
--- stay registered.
---
---@param self table The applet instance.
---@return boolean freed Always false (applet is never freed).
function free(self)
	if self.nativeNowPlaying then
		self.nativeNowPlaying:shutdown()
	end
	if self.activeOpmlNavigator then
		self.activeOpmlNavigator:close()
	end
	return false
end

--- Builds the localized status line for the last selected station.
---
---@param self table The applet instance.
---@return string text "Idle" text, or the playing/stopped template with
---  the station name substituted.
---@return integer|nil count Substitution count from gsub (absent when
---  idle).
function _statusText(self)
	if not self.lastStation then
		return self:string("STANDALONE_RADIO_STATUS_IDLE")
	end

	local prefix = self.streamPlayer
			and self.streamPlayer:isPlaying()
			and self:string("STANDALONE_RADIO_STATUS_PLAYING")
		or self:string("STANDALONE_RADIO_STATUS_STOPPED")
	return tostring(prefix):gsub(
		"%%s",
		Stations.displayName(self.lastStation, self)
	)
end

--- Shows a text popup that hides itself after a delay.
---
---@param self table The applet instance.
---@param text string|table Text (or localized string) to display.
---@param duration integer|nil Display time in milliseconds (default 1800).
function _showPopup(self, text, duration)
	local popup = Popup("popup", text)
	popup:addWidget(Label("text", text))
	popup:show()

	local timer = Timer(duration or 1800, function()
		popup:hide()
	end, true)
	timer:start()
end

-- playlistResolved: a resolved copy keeps source/preset; never re-resolve it.
--- Starts playing a station, resolving it first when needed.
---
--- Saved user-station presets are re-read from the user station list
--- (keeping the preset number); OPML folders are rejected with a popup;
--- playlist URLs are resolved via the station's OPML client and the
--- result replayed. Otherwise starts the stream, caches the logo and
--- records a Radio Browser click. Failures show a popup.
---
---@param self table The applet instance.
---@param station table|nil Station to play; nil is ignored.
---@param playlistResolved boolean|nil True when `station` is already a
---  resolved copy that must not be resolved again.
function _playStation(self, station, playlistResolved)
	if not station then
		return
	end
	if
		not playlistResolved
		and station.source == "user"
		and station.preset
		and self.userStations
	then
		local current, err = self.userStations:resolve(station.id)
		if not current then
			log:warn(
				"StandaloneRadio: saved user station unavailable id=",
				tostring(station.id),
				" reason=",
				tostring(err)
			)
			self:_showPopup(
				self:string("STANDALONE_RADIO_USER_STATION_UNAVAILABLE"),
				3500
			)
			return
		end
		local resolved = {}
		for key, value in pairs(current) do
			resolved[key] = value
		end
		resolved.preset = station.preset
		station = resolved
	end

	if station.type == "opml" then
		self:_showPopup(
			self:string("STANDALONE_RADIO_USER_STATION_UNAVAILABLE")
		)
		return
	end
	self:_cancelPendingPlay()
	local playlistGeneration = self.playlistRequestGeneration
	if
		station.requiresResolution
		or (not station.hls and OpmlClient.isPlaylistUrl(station.url))
	then
		local resolver = self.opmlClients and self.opmlClients[station.provider]
			or self.radioFeeds
		self.playlistClient = resolver
		resolver:resolveStation(station, function(resolved, err, code)
			if self.playlistRequestGeneration ~= playlistGeneration then
				return
			end
			if not resolved then
				log:warn(
					"StandaloneRadio: OPML playlist resolution failed: ",
					tostring(err)
				)
				self:_showPopup(
					self:string(
						code == "hls_unsupported"
								and "STANDALONE_RADIO_HLS_UNSUPPORTED"
							or "STANDALONE_RADIO_FAILED"
					),
					5000
				)
				return
			end
			_logInfo(
				"OPML playlist resolved ",
				UrlTransport.redact(station.url),
				" -> ",
				UrlTransport.redact(resolved.url)
			)
			self:_playStation(resolved, true)
		end)
		return
	end

	self.streamPlayer:start(station)
	if self.logoCache then
		self.logoCache:ensure(station, function(path)
			if path then
				self.presetStore:updateLogo(station)
			end
		end)
	end
	if station.source == "radiobrowser" then
		self.radioBrowser:recordClick(station)
	end
end

-- Stop, Pause and another source supersede a selection that is still
-- resolving its playlist.
--- Invalidates any in-flight playlist resolution.
---
--- Bumps the playlist request generation so late results are ignored and
--- cancels the pending request on the active and radiofeeds clients.
---
---@param self table The applet instance.
function _cancelPendingPlay(self)
	self.playlistRequestGeneration = (self.playlistRequestGeneration or 0) + 1
	if self.playlistClient and self.playlistClient.cancelPlaylist then
		self.playlistClient:cancelPlaylist()
	end
	if self.radioFeeds and self.radioFeeds.cancelPlaylist then
		self.radioFeeds:cancelPlaylist()
	end
end

--- Saves the current station to a preset slot.
---
--- Shows a popup when no station is selected. On success fetches the
--- station logo for the preset, shows a confirmation popup and refreshes
--- the menu.
---
---@param self table The applet instance.
---@param number integer Preset number (1-6).
function _assignPreset(self, number)
	if not self:_ensureComponents() then
		return
	end

	local station = self.streamPlayer:getCurrentStation()
	if not station then
		_logInfo("no station selected for preset ", tostring(number))
		self:_showPopup(self:string("STANDALONE_RADIO_NO_STATION_SELECTED"))
		return
	end

	_logInfo(
		"assigning ",
		Stations.displayName(station, self),
		" to preset ",
		tostring(number)
	)
	local saved = self.presetStore:assign(number, station)
	if saved then
		-- Persist the JSON favicon URL immediately; if the artwork has not yet
		-- arrived, this second lazy request is harmless and updates the preset.
		self.logoCache:ensure(station, function(path)
			if path then
				self.presetStore:updateLogo(station)
			end
		end)
		-- Parenthesized: gsub also returns a count, which would become the duration.
		self:_showPopup(
			(
				tostring(self:string("STANDALONE_RADIO_PRESET_SAVED")):gsub(
					"%%d",
					tostring(number)
				)
			)
		)
		self:_refreshMenu()
	end
end

--- Rebuilds the top-level Standalone Radio menu if it is open.
---
--- Lists Radio Browser, radiofeeds, TuneIn and user stations entries.
---
---@param self table The applet instance.
function _refreshMenu(self)
	if not self.menuWidget then
		return
	end

	local items = {
		{
			text = self:string("STANDALONE_RADIO_BROWSER"),
			sound = "SELECT",
			weight = 1,
			--- Opens the Radio Browser menu.
			callback = function()
				self:radioBrowserMenu()
			end,
		},
		{
			text = self:string("STANDALONE_RADIO_RADIOFEEDS"),
			sound = "SELECT",
			weight = 2,
			--- Opens the radiofeeds OPML root directory.
			callback = function()
				self:radioFeedsMenu(
					self.radioFeeds:rootUrl(),
					self:string("STANDALONE_RADIO_RADIOFEEDS")
				)
			end,
		},
		{
			text = self:string("STANDALONE_RADIO_TUNEIN"),
			sound = "SELECT",
			weight = 3,
			--- Opens the TuneIn OPML root directory.
			callback = function()
				self:tuneInMenu()
			end,
		},
		{
			text = self:string("STANDALONE_RADIO_USER_STATIONS"),
			sound = "SELECT",
			weight = 4,
			--- Opens the user stations and favorites menu.
			callback = function()
				self:userStationsMenu()
			end,
		},
	}

	self.menuWidget:setItems(items)
	self.menuWidget:reLayout()
end

--- Returns the Radio Browser country selected in settings.
---
--- An invalid or missing code is replaced with the default ("NL") and the
--- settings are stored.
---
---@param self table The applet instance.
---@return string code ISO country code.
function _selectedCountryCode(self)
	local settings = self:getSettings() or {}
	local code = settings.selectedCountryCode
	if not Countries.validCode(code) then
		code = DEFAULT_COUNTRY_CODE
		settings.selectedCountryCode = code
		self:setSettings(settings)
		self:storeSettings()
	end
	return code
end

--- Makes a country directory the active one and re-renders the browser.
---
---@param self table The applet instance.
---@param code string Country code of the directory.
---@param directory table|nil Directory handle, or nil when none is cached.
function _setDirectory(self, code, directory)
	self.activeCountryCode = code
	self.activeDirectory = directory
	self:_renderRadioBrowserMenu()
end

--- Downloads a fresh Radio Browser directory for a country.
---
--- Results are applied only while the country and directory identity are
--- still current. On failure the error is shown only when no stations are
--- available. With `showProgress`, the loading count is rendered.
---
---@param self table The applet instance.
---@param code string Country code to refresh.
---@param showProgress boolean True to show a loading line and counter.
---@return boolean started True when a refresh was started.
function _refreshCountry(self, code, showProgress)
	local identity = self.directoryIdentity
	local started = self.radioBrowser:refresh(code, function(directory, err)
		-- A completed background fetch may update its own cache, but never the
		-- current country view after the user has switched away.
		if
			code ~= self.activeCountryCode
			or identity ~= self.directoryIdentity
		then
			return
		end
		if directory then
			self.directoryError = nil
			self.directoryRefreshing = nil
			self.directoryLoadingCount = nil
			self:_setDirectory(code, directory)
		elseif not self.activeDirectory or self.activeDirectory.count == 0 then
			self.directoryError = err
			self.directoryRefreshing = nil
			self.directoryLoadingCount = nil
			self:_renderRadioBrowserMenu()
		else
			self.directoryRefreshing = nil
			self.directoryLoadingCount = nil
			self:_renderRadioBrowserMenu()
		end
	end, function(count)
		if
			showProgress
			and code == self.activeCountryCode
			and identity == self.directoryIdentity
		then
			self.directoryLoadingCount = count
			self:_renderRadioBrowserMenu()
		end
	end)
	if
		started
		and showProgress
		and code == self.activeCountryCode
		and identity == self.directoryIdentity
	then
		self.directoryRefreshing = true
		self.directoryLoadingCount = 0
		self:_renderRadioBrowserMenu()
	end
	return started
end

--- Switches the Radio Browser view to a country.
---
--- Loads the cached directory immediately and refreshes it in the
--- background when stale, or with progress when nothing is cached.
---
---@param self table The applet instance.
---@param code string Country code to activate.
function _activateCountry(self, code)
	self.directoryIdentity = (self.directoryIdentity or 0) + 1
	self.directoryError = nil
	self.directoryRefreshing = nil
	self.directoryLoadingCount = nil
	local directory, stale = self.radioBrowser:loadCache(code)
	self:_setDirectory(code, directory)
	if directory then
		if stale then
			self:_refreshCountry(code, false)
		end
	else
		self:_refreshCountry(code, true)
	end
end

--- Converts stations to SimpleMenu items that play them when selected.
---
--- OPML stations also get a context-menu action. An empty list yields a
--- single "no stations" item.
---
---@param self table The applet instance.
---@param stations table[]|nil Stations to list.
---@return table[] items Menu items.
function _stationItems(self, stations)
	local items = {}
	for index, station in ipairs(stations or {}) do
		local selectedStation = station
		items[#items + 1] = {
			text = Stations.displayName(selectedStation, self),
			sound = "SELECT",
			weight = index,
			cmCallback = selectedStation.provider and function()
				self:_showOpmlStationActions(selectedStation)
			end or nil,
			--- Logs and plays the selected station.
			callback = function()
				_logInfo(
					"selected station ",
					Stations.displayName(selectedStation, self)
				)
				self:_playStation(selectedStation)
			end,
		}
	end
	if #items == 0 then
		items[1] = {
			text = self:string("STANDALONE_RADIO_NO_STATIONS"),
			style = "item",
			weight = 0,
		}
	end
	return items
end

--- Opens a window listing stations.
---
---@param self table The applet instance.
---@param title string|table Window title.
---@param stations table[]|nil Stations to list.
function _showStationList(self, title, stations)
	local window = Window("text_list", title)
	local menu = SimpleMenu("menu")
	menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
	window:addWidget(menu)
	menu:setItems(self:_stationItems(stations))
	self:tieAndShowWindow(window)
end

-- Reuse Jive's bounded artwork queue/cache and Base routing; no image decoder
-- or independent downloader is introduced for directory icons.
--- Creates a menu icon for a station or OPML entry logo.
---
--- Prefers a locally cached logo served by the StandaloneBase web server,
--- otherwise the remote logo URL; the image is fetched through the current
--- SlimServer's artwork queue at 40x40.
---
---@param self table The applet instance.
---@param station table Station or entry with logo fields.
---@return table|nil icon Jive Icon, or nil when there is no URL, Icon
---  module or current server.
function _customItemIcon(self, station)
	local url = station.remoteLogo or station.image or station.icon
	if station.localLogoPath and station.logoFile then
		local file = io.open(station.localLogoPath, "rb")
		if file then
			file:close()
			local available, helper =
				pcall(require, "applets.StandaloneBase.ImageRender")
			local port = available and helper.webPort() or 80
			url = "http://127.0.0.1:"
				.. port
				.. "/api/radio/logos/"
				.. station.logoFile
		end
	end
	if not url or url == "" then
		return nil
	end
	local haveIcon, Icon = pcall(require, "jive.ui.Icon")
	local haveServer, SlimServer = pcall(require, "jive.slim.SlimServer")
	local server = haveServer and SlimServer:getCurrentServer()
	if not haveIcon or not server then
		return nil
	end
	local icon = Icon("icon")
	server:fetchArtwork(url, icon, "40x40")
	return icon
end

--- Fills the open user stations menu.
---
--- Reloads user stations and appends saved favorites. OPML entries open a
--- custom OPML navigator (first 24 get logo icons); others play directly.
---
---@param self table The applet instance.
function _renderUserStations(self)
	if not self.userStationsMenuWidget then
		return
	end
	local stations, err = self.userStations:reload()
	local combined = {}
	for _, station in ipairs(stations or {}) do
		combined[#combined + 1] = station
	end
	for _, station in ipairs(self.presetStore:getFavorites()) do
		combined[#combined + 1] = station
	end
	stations = combined
	local items = {}
	for index, station in ipairs(stations or {}) do
		local selected = station
		items[#items + 1] = {
			text = Stations.displayName(selected, self)
				.. (selected.type == "opml" and "  >" or ""),
			sound = "SELECT",
			weight = index,
			icon = selected.type == "opml"
					and index <= 24
					and self:_customItemIcon(selected)
				or nil,
			--- Opens the selected OPML folder or plays the selected station.
			callback = function()
				_logInfo("selected user station id=", selected.id)
				if selected.type == "opml" then
					self.opmlClients = self.opmlClients or {}
					self.opmlClients.custom = self.opmlClients.custom
						or OpmlClient.new({
							log = log,
							httpsProxyStatus = self.httpsProxyStatus,
							provider = OpmlProviders.get("custom"),
						})
					self:_getOpmlNavigator("custom")
						:open(selected.url, selected.name)
				else
					self:_playStation(selected)
				end
			end,
		}
	end
	if #items == 0 then
		items[1] = {
			text = self:string(
				err and "STANDALONE_RADIO_USER_STATIONS_UNAVAILABLE"
					or "STANDALONE_RADIO_NO_USER_STATIONS"
			),
			style = "item",
			weight = 0,
		}
	end
	self.userStationsMenuWidget:setItems(items)
	self.userStationsMenuWidget:reLayout()
end

--- Opens the user stations and favorites window.
---
--- The list is re-rendered whenever the window becomes active.
---
---@param self table The applet instance.
function userStationsMenu(self)
	if not self:_ensureComponents() then
		return
	end
	local window =
		Window("text_list", self:string("STANDALONE_RADIO_USER_STATIONS"))
	local menu = SimpleMenu("menu")
	menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
	window:addWidget(menu)
	self.userStationsMenuWidget = menu
	window:addListener(EVENT_WINDOW_ACTIVE, function()
		self:_renderUserStations()
	end)
	window:addListener(EVENT_WINDOW_POP, function()
		self.userStationsMenuWidget = nil
	end)
	self:_renderUserStations()
	self:tieAndShowWindow(window)
end

--- Opens a paged list of all stations in the active directory.
---
---@param self table The applet instance.
function _showAllStations(self)
	local directory = self.activeDirectory
	if not directory then
		self:_showStationList(self:string("STANDALONE_RADIO_ALL_STATIONS"), {})
		return
	end
	local window =
		Window("text_list", self:string("STANDALONE_RADIO_ALL_STATIONS"))
	local menu = SimpleMenu("menu")
	menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
	window:addWidget(menu)
	local showPage
	--- Shows one page of stations with previous/next page items.
	---
	---@param offset integer Zero-based index of the first station.
	showPage = function(offset)
		local stations = self.radioBrowser:readPage(
			directory,
			offset,
			ALL_STATIONS_PAGE_SIZE
		) or {}
		local items = self:_stationItems(stations)
		if offset > 0 then
			items[#items + 1] = {
				text = self:string("STANDALONE_RADIO_PREVIOUS_PAGE"),
				sound = "SELECT",
				weight = ALL_STATIONS_PAGE_SIZE + 1,
				--- Shows the previous page.
				callback = function()
					showPage(offset - ALL_STATIONS_PAGE_SIZE)
				end,
			}
		end
		if offset + #stations < directory.count then
			items[#items + 1] = {
				text = self:string("STANDALONE_RADIO_NEXT_PAGE"),
				sound = "SELECT",
				weight = ALL_STATIONS_PAGE_SIZE + 2,
				--- Shows the next page.
				callback = function()
					showPage(offset + ALL_STATIONS_PAGE_SIZE)
				end,
			}
		end
		menu:setItems(items)
		menu:reLayout()
	end
	showPage(0)
	self:tieAndShowWindow(window)
end

--- Opens the most popular stations of the active directory.
---
--- Shows a loading item while the asynchronous ranking runs; stale results
--- from an earlier request are ignored.
---
---@param self table The applet instance.
function _showPopular(self)
	local window = Window("text_list", self:string("STANDALONE_RADIO_POPULAR"))
	local menu = SimpleMenu("menu")
	menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
	window:addWidget(menu)
	menu:setItems({
		{
			text = self:string("STANDALONE_RADIO_LOADING"),
			style = "item",
			weight = 0,
		},
	})
	self:tieAndShowWindow(window)

	self.popularIdentity = (self.popularIdentity or 0) + 1
	local identity = self.popularIdentity
	self.radioBrowser:popularAsync(
		self.activeDirectory,
		POPULAR_LIMIT,
		function(ranked, err)
			if identity ~= self.popularIdentity then
				return
			end
			if err then
				log:warn(
					"StandaloneRadio: popular scan failed: ",
					tostring(err)
				)
			end
			menu:setItems(self:_stationItems(ranked or {}))
			menu:reLayout()
		end
	)
end

--- Opens a window with Radio Browser search results.
---
--- Searches the active directory asynchronously (trimmed query, up to 250
--- matches); results of superseded searches are ignored.
---
---@param self table The applet instance.
---@param query string|nil Search text.
function _showSearchResults(self, query)
	query = tostring(query or ""):gsub("^%s*(.-)%s*$", "%1")
	local window = Window("text_list", self:string("STANDALONE_RADIO_SEARCH"))
	local menu = SimpleMenu("menu")
	menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
	window:addWidget(menu)
	menu:setItems({
		{
			text = self:string("STANDALONE_RADIO_LOADING"),
			style = "item",
			weight = 0,
		},
	})
	self:tieAndShowWindow(window)

	self.searchIdentity = (self.searchIdentity or 0) + 1
	local identity = self.searchIdentity
	self.radioBrowser:searchAsync(
		self.activeDirectory,
		query,
		SEARCH_RESULT_LIMIT,
		function(matches, err)
			if identity ~= self.searchIdentity then
				return
			end
			if err then
				log:warn("StandaloneRadio: search failed: ", tostring(err))
			end
			menu:setItems(self:_stationItems(matches or {}))
			menu:reLayout()
		end
	)
end

--- Opens the on-screen keyboard for a Radio Browser search.
---
---@param self table The applet instance.
function _showSearch(self)
	local window = Window("text_list", self:string("STANDALONE_RADIO_SEARCH"))
	--- Opens the results window for the entered query.
	---
	---@param value string|nil Text entered on the keyboard.
	---@return boolean accepted Always true.
	local function submitSearch(value)
		local query = tostring(value or "")
		_logInfo("search submitted query=", query)
		-- Push results above the keyboard. Hiding this window first races the
		-- touchscreen's finish action and can leave the screen unchanged.
		self:_showSearchResults(query)
		return true
	end
	local input = Textinput(
		"textinput",
		Textinput.textValue("", 0, 64),
		function(_, value)
			return submitSearch(value)
		end
	)
	local backspace = Keyboard.backspace()
	local group = Group(
		"keyboard_textinput",
		{ textinput = input, backspace = backspace }
	)
	window:addWidget(group)
	window:addWidget(Keyboard("keyboard", "qwerty", input))
	window:focusWidget(group)
	self:tieAndShowWindow(window)
end

--- Percent-encodes a value for use in a URL query.
---
--- Unreserved characters (alphanumerics, "-", "_", ".", "~") are kept.
---
---@param value any Value to encode (nil becomes "").
---@return string encoded Encoded string.
local function urlEncode(value)
	return (
		tostring(value or ""):gsub("([^%w%-_%.~])", function(character)
			return string.format("%%%02X", string.byte(character))
		end)
	)
end

--- Returns the OPML navigator for a provider, creating it on first use.
---
--- The navigator is given a Jive UI adapter. Any other active navigator is
--- closed and this one becomes active.
---
---@param self table The applet instance.
---@param provider string Provider key ("radiofeeds", "tunein", "custom").
---@return table navigator OpmlNavigator instance.
function _getOpmlNavigator(self, provider)
	self.opmlNavigators = self.opmlNavigators or {}
	local navigator = self.opmlNavigators[provider]
	if not navigator then
		local client = assert(
			self.opmlClients and self.opmlClients[provider]
				or (provider == "radiofeeds" and self.radioFeeds)
		)
		navigator = OpmlNavigator.new({
			client = client,
			cacheTtl = client.provider and client.provider.directoryCacheTtl,
			ui = {
				--- Creates a list window with a sorted menu.
				---
				---@param title string|table Window title.
				---@return table window Jive Window.
				---@return table menu Jive SimpleMenu added to it.
				window = function(title)
					local window = Window("text_list", title)
					local menu = SimpleMenu("menu")
					menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
					window:addWidget(menu)
					return window, menu
				end,
				--- Registers window inactive, pop and active listeners.
				---
				---@param window table Jive Window.
				---@param inactive function EVENT_WINDOW_INACTIVE handler.
				---@param pop function EVENT_WINDOW_POP handler.
				---@param active function EVENT_WINDOW_ACTIVE handler.
				listen = function(window, inactive, pop, active)
					window:addListener(EVENT_WINDOW_INACTIVE, inactive)
					window:addListener(EVENT_WINDOW_POP, pop)
					window:addListener(EVENT_WINDOW_ACTIVE, active)
				end,
				--- Shows a navigator window tied to this applet.
				---
				---@param window table Jive Window.
				show = function(window)
					self:tieAndShowWindow(window)
				end,
				--- Maps a navigator text key to a localized string.
				---
				---@param key string Key such as "loading" or "failed".
				---@return string|table text Localized string.
				text = function(key)
					local tokens = {
						podcastEmpty = "STANDALONE_RADIO_PODCAST_EMPTY",
						search = "STANDALONE_RADIO_SEARCH",
						loading = "STANDALONE_RADIO_LOADING",
						empty = "STANDALONE_RADIO_NO_STATIONS",
						untitled = "STANDALONE_RADIO_OPML_UNTITLED",
						failed = provider == "radiofeeds"
								and "STANDALONE_RADIO_RADIOFEEDS_FAILED"
							or "STANDALONE_RADIO_OPML_FAILED",
					}
					return self:string(tokens[key])
				end,
				--- Builds a logo icon for an OPML entry.
				---
				---@param entry table OPML entry.
				---@return table|nil icon Jive Icon or nil.
				icon = function(entry)
					return self:_customItemIcon(entry)
				end,
				--- Opens the keyboard for an OPML search entry.
				---
				---@param entry table Search entry with `title` and `url`.
				---@param submit fun(url: string) Called with the search URL.
				---@param cancel function|nil Called when the window is popped.
				search = function(entry, submit, cancel)
					self:_showOpmlSearchInput(entry, submit, cancel)
				end,
				--- Plays a station chosen in the navigator.
				---
				---@param station table Station to play.
				play = function(station)
					self:_playStation(station)
				end,
				--- Shows the favorite/preset actions for a station.
				---
				---@param station table Station to act on.
				actions = function(station)
					self:_showOpmlStationActions(station)
				end,
				--- Converts stations to playable menu items.
				---
				---@param stations table[] Stations to list.
				---@return table[] items Menu items.
				stations = function(stations)
					return self:_stationItems(stations)
				end,
				--- Logs a navigator error; shows a popup unless quiet.
				---
				---@param err any Error description.
				---@param quiet boolean|nil True to only log.
				error = function(err, quiet)
					log:warn(
						"StandaloneRadio: OPML ",
						provider,
						": ",
						tostring(err)
					)
					if not quiet then
						self:_showPopup(self:string("STANDALONE_RADIO_FAILED"))
					end
				end,
			},
		})
		self.opmlNavigators[provider] = navigator
	end
	if self.activeOpmlNavigator and self.activeOpmlNavigator ~= navigator then
		self.activeOpmlNavigator:close()
	end
	self.activeOpmlNavigator = navigator
	return navigator
end

--- Opens the keyboard for an OPML search.
---
--- On submit the trimmed query is percent-encoded into the entry URL's
--- "{QUERY}" placeholder and passed to `submit`; empty input is refused.
---
---@param self table The applet instance.
---@param entry table Search entry with `title` and `url` template.
---@param submit fun(url: string) Called with the search URL.
---@param cancel function|nil Called when the window is popped.
function _showOpmlSearchInput(self, entry, submit, cancel)
	local window = Window("text_list", entry.title)
	if cancel then
		window:addListener(EVENT_WINDOW_POP, cancel)
	end
	local input = Textinput(
		"textinput",
		Textinput.textValue("", 0, 64),
		function(_, value)
			local query = tostring(value or ""):match("^%s*(.-)%s*$")
			if query == "" then
				return false
			end
			-- Percent escapes in a replacement string are interpreted by gsub.
			-- Return the encoded query from a function to preserve its bytes.
			local url = string.gsub(entry.url, "{QUERY}", function()
				return urlEncode(query)
			end)
			submit(url)
			return true
		end
	)
	local backspace = Keyboard.backspace()
	local group = Group(
		"keyboard_textinput",
		{ textinput = input, backspace = backspace }
	)
	window:addWidget(group)
	window:addWidget(Keyboard("keyboard", "qwerty", input))
	window:focusWidget(group)
	self:tieAndShowWindow(window)
end

--- Starts a radiofeeds search via the radiofeeds navigator.
---
---@param self table The applet instance.
---@param entry table|nil Search entry; nil uses the provider's default.
---@return nil result Result of OpmlNavigator:search (nothing).
function _showRadioFeedsSearch(self, entry)
	return self:_getOpmlNavigator("radiofeeds"):search(entry)
end
--- Opens a radiofeeds search result URL as a search directory.
---
---@param self table The applet instance.
---@param url string Search result URL.
---@param title string|table Window title.
---@return nil result Result of OpmlNavigator:open (nil).
function _showRadioFeedsSearchResults(self, url, title)
	return self:_getOpmlNavigator("radiofeeds"):open(url, title, nil, true)
end
--- Converts radiofeeds OPML entries to menu items.
---
---@param self table The applet instance.
---@param entries table[]|nil OPML entries.
---@return table[] items Menu items from OpmlNavigator:items.
function _radioFeedsItems(self, entries)
	return self:_getOpmlNavigator("radiofeeds"):items(entries)
end
--- Opens already-loaded radiofeeds entries in a new window.
---
---@param self table The applet instance.
---@param title string|table Window title.
---@param entries table[] Inline OPML entries.
---@return nil result Result of OpmlNavigator:open (nil).
function _showRadioFeedsEntries(self, title, entries)
	return self:_getOpmlNavigator("radiofeeds"):open(nil, title, entries)
end
--- Opens a radiofeeds OPML directory.
---
---@param self table The applet instance.
---@param url string Directory URL.
---@param title string|table Window title.
---@return nil result Result of OpmlNavigator:open (nil).
function radioFeedsMenu(self, url, title)
	if not self:_ensureComponents() then
		return
	end
	return self:_getOpmlNavigator("radiofeeds"):open(url, title)
end

--- Opens the TuneIn OPML root directory.
---
---@param self table The applet instance.
---@return nil result Result of OpmlNavigator:open (nil).
function tuneInMenu(self)
	if not self:_ensureComponents() then
		return
	end
	return self:_getOpmlNavigator("tunein"):open(
		self.opmlClients.tunein:rootUrl(),
		self:string("STANDALONE_RADIO_TUNEIN")
	)
end

--- Opens the actions window for a station.
---
--- Offers "save favorite" and assignment to presets 1-6.
---
---@param self table The applet instance.
---@param station table Station to act on.
function _showOpmlStationActions(self, station)
	local window = Window("text_list", station.name)
	local menu = SimpleMenu("menu")
	window:addWidget(menu)
	local items = {
		{
			text = self:string("STANDALONE_RADIO_SAVE_FAVORITE"),
			sound = "SELECT",
			weight = 0,
			--- Saves the station as a favorite and shows the result.
			callback = function()
				local saved = self.presetStore:saveFavorite(station)
				self:_showPopup(
					self:string(
						saved and "STANDALONE_RADIO_FAVORITE_SAVED"
							or "STANDALONE_RADIO_FAILED"
					)
				)
			end,
		},
	}
	for i = 1, 6 do
		local number = i
		items[#items + 1] = {
			text = self:string("STANDALONE_RADIO_PRESET") .. " " .. i,
			sound = "SELECT",
			weight = i,
			--- Assigns the station to this preset and closes the window.
			callback = function()
				self.presetStore:assign(number, station)
				window:hide()
			end,
		}
	end
	menu:setItems(items)
	self:tieAndShowWindow(window)
end

--- Opens the Radio Browser country picker.
---
--- The current country is marked with "*".
---
---@param self table The applet instance.
function _showCountryMenu(self)
	local window = Window("text_list", self:string("STANDALONE_RADIO_COUNTRY"))
	local menu = SimpleMenu("menu")
	menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
	window:addWidget(menu)
	local selected = self:_selectedCountryCode()
	local items = {}
	for index, country in ipairs(Countries.all()) do
		local selectedCountry = country
		items[#items + 1] = {
			text = selectedCountry.name
				.. (selectedCountry.code == selected and " *" or ""),
			sound = "SELECT",
			weight = index,
			--- Stores and activates the chosen country, then closes the picker.
			callback = function()
				if selectedCountry.code ~= self:_selectedCountryCode() then
					local settings = self:getSettings()
					local previous = settings.selectedCountryCode
					settings.selectedCountryCode = selectedCountry.code
					self:storeSettings()
					_logInfo(
						"country changed ",
						tostring(previous),
						" -> ",
						selectedCountry.code
					)
					self:_activateCountry(selectedCountry.code)
				end
				window:hide()
			end,
		}
	end
	menu:setItems(items)
	self:tieAndShowWindow(window)
end

--- Fills the open Radio Browser menu.
---
--- Shows search, popular and all-stations entries (with counts), the
--- country picker, refresh, and an error or loading status line.
---
---@param self table The applet instance.
function _renderRadioBrowserMenu(self)
	if not self.browserMenuWidget then
		return
	end
	local code = self.activeCountryCode or self:_selectedCountryCode()
	local stationCount = self.activeDirectory and self.activeDirectory.count
		or nil
	local popularCount = stationCount
			and (stationCount > POPULAR_LIMIT and POPULAR_LIMIT or stationCount)
		or nil
	local popularLabel = tostring(self:string("STANDALONE_RADIO_POPULAR"))
	local allStationsLabel =
		tostring(self:string("STANDALONE_RADIO_ALL_STATIONS"))
	if popularCount then
		popularLabel = popularLabel .. " (" .. tostring(popularCount) .. ")"
	end
	if stationCount then
		allStationsLabel = allStationsLabel
			.. " ("
			.. tostring(stationCount)
			.. ")"
	end
	local items = {
		{
			text = self:string("STANDALONE_RADIO_SEARCH"),
			sound = "SELECT",
			weight = 1,
			--- Opens the Radio Browser search keyboard.
			callback = function()
				self:_showSearch()
			end,
		},
		{
			text = popularLabel,
			sound = "SELECT",
			weight = 2,
			--- Opens the popular stations list.
			callback = function()
				self:_showPopular()
			end,
		},
		{
			text = allStationsLabel,
			sound = "SELECT",
			weight = 3,
			--- Opens the paged list of all stations.
			callback = function()
				self:_showAllStations()
			end,
		},
		{
			text = tostring(self:string("STANDALONE_RADIO_COUNTRY"))
				.. ": "
				.. Countries.displayName(code),
			sound = "SELECT",
			weight = 4,
			--- Opens the country picker.
			callback = function()
				self:_showCountryMenu()
			end,
		},
		{
			text = self:string("STANDALONE_RADIO_REFRESH"),
			sound = "SELECT",
			weight = 5,
			--- Refreshes the country directory with progress.
			callback = function()
				self:_refreshCountry(code, true)
			end,
		},
	}
	if self.directoryError then
		items[#items + 1] = {
			text = self:string("STANDALONE_RADIO_BROWSER_FAILED"),
			style = "item",
			weight = 6,
		}
	elseif not self.activeDirectory or self.directoryRefreshing then
		local loading =
			tostring(self:string("STANDALONE_RADIO_LOADING_STATIONS"))
		if self.directoryLoadingCount then
			loading = loading .. " " .. tostring(self.directoryLoadingCount)
		end
		items[#items + 1] = { text = loading, style = "item", weight = 6 }
	end
	self.browserMenuWidget:setItems(items)
	self.browserMenuWidget:reLayout()
end

--- Opens the Radio Browser window and activates the selected country.
---
---@param self table The applet instance.
function radioBrowserMenu(self)
	if not self:_ensureComponents() then
		return
	end
	local window = Window("text_list", self:string("STANDALONE_RADIO_BROWSER"))
	local menu = SimpleMenu("menu")
	menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
	window:addWidget(menu)
	self.browserMenuWidget = menu
	window:addListener(EVENT_WINDOW_POP, function()
		self.browserMenuWidget = nil
	end)
	-- Populate the browser before showing its window. Stock Jive menus can
	-- otherwise display an empty first frame while the directory activates.
	self:_renderRadioBrowserMenu()
	self:tieAndShowWindow(window)
	self:_activateCountry(self:_selectedCountryCode())
end

--- Opens the top-level Standalone Radio menu.
---
--- Also enables standalone controls and checks the HTTPS proxy status.
---
---@param self table The applet instance.
function menu(self)
	if not self:_ensureComponents() then
		return
	end

	local window = Window("text_list", self:string("STANDALONE_RADIO"))
	local menu = SimpleMenu("menu")
	menu:setComparator(SimpleMenu.itemComparatorWeightAlpha)
	window:addWidget(menu)

	self.menuWidget = menu
	self:enableStandaloneMode()
	self:_refreshMenu()
	window:addListener(EVENT_WINDOW_POP, function()
		self.menuWidget = nil
	end)
	self:tieAndShowWindow(window)
	self.httpsProxyStatus:check(false)
end

--- Schedules the automated startup self-test.
---
--- Removes the autotest marker file and plays preset 1 after 5 seconds.
---
---@param self table The applet instance.
function scheduleStartupTest(self)
	if not self:_ensureComponents() then
		return
	end

	_logInfo("startup self-test scheduled")
	os.remove(AUTOTEST_MARKER)
	self._startupTimer = Timer(5000, function()
		_logInfo("startup self-test starting preset 1")
		self:_playStation(self.presetStore:getPreset(1))
	end, true)
	self._startupTimer:start()
end

--- Registers the global preset, play, pause and stop listeners once.
---
--- Preset keys play or save presets; transport keys act only while the
--- radio owns playback, except Play, which may resume the last station on
--- the local LMS player when stopped. A Play IR press is intercepted while
--- powered off.
---
---@param self table The applet instance.
function enableStandaloneMode(self)
	if not self:_ensureComponents() or self.listenerHandles then
		return
	end

	_logInfo("standalone mode controls enabled")
	self.listenerHandles = {}

	--- Plays a preset station, waking the device if it is powered off.
	---
	---@param _ any Unused (listener object).
	---@param event table The triggering action event (unused).
	---@param station table|nil Station stored in the preset.
	---@return integer result EVENT_CONSUME, or EVENT_UNUSED for an empty
	---  preset.
	local function playPreset(_, event, station)
		if station then
			_logInfo("preset action ", station.id)
			if jiveMain:getSoftPowerState() == "off" then
				jiveMain:setSoftPowerState("on")
			end
			self:_playStation(station)
		else
			return EVENT_UNUSED
		end
		return EVENT_CONSUME
	end

	for i = 1, 6 do
		table.insert(
			self.listenerHandles,
			Framework:addActionListener(
				"play_preset_" .. i,
				self,
				function(_, event)
					local station = self.presetStore:getPreset(i)
					return playPreset(self, event, station)
				end,
				-100
			)
		)
		table.insert(
			self.listenerHandles,
			Framework:addActionListener("set_preset_" .. i, self, function()
				if not self.streamPlayer.ownsPlayback then
					return EVENT_UNUSED
				end
				self:_assignPreset(i)
				return EVENT_CONSUME
			end, -100)
		)
	end

	--- Handles Stop: cancels pending resolution and stops radio playback.
	---
	---@return integer result EVENT_CONSUME, or EVENT_UNUSED when the radio
	---  does not own playback.
	local function stopAction()
		self:_cancelPendingPlay()
		if not self.streamPlayer.ownsPlayback then
			return EVENT_UNUSED
		end
		self.streamPlayer:stop()
		return EVENT_CONSUME
	end
	table.insert(
		self.listenerHandles,
		Framework:addActionListener("pause", self, function()
			self:_cancelPendingPlay()
			if not self.streamPlayer.ownsPlayback then
				return EVENT_UNUSED
			end
			self.streamPlayer:pause()
			return EVENT_CONSUME
		end, -100)
	)
	table.insert(
		self.listenerHandles,
		Framework:addActionListener("stop", self, stopAction, -100)
	)
	--- Handles Play: resumes radio playback or restarts the last station.
	---
	--- When the radio does not own playback, restarts the last station only
	--- on the local LMS player and only when powered off or after a radio
	--- stop. Wakes the device when it is powered off.
	---
	---@return integer result EVENT_CONSUME, or EVENT_UNUSED to pass on.
	local function playAction()
		if not self.streamPlayer.ownsPlayback then
			local player = appletManager:callService("getCurrentPlayer")
			local server = player
				and player:isLocal()
				and player:getSlimServer()
			if
				not hasServerMigration
				or not server
				or server.id ~= ServerMigration.LOCAL_UUID
				or not self.lastStation
			then
				return EVENT_UNUSED
			end
			if
				jiveMain:getSoftPowerState() ~= "off"
				and not self.streamPlayer.resumeAfterStop
			then
				return EVENT_UNUSED
			end
			if jiveMain:getSoftPowerState() == "off" then
				jiveMain:setSoftPowerState("on")
			end
			self:_playStation(self.lastStation)
			return EVENT_CONSUME
		end
		if jiveMain:getSoftPowerState() == "off" then
			jiveMain:setSoftPowerState("on")
		end
		self.streamPlayer:play()
		return EVENT_CONSUME
	end
	-- Framework sorts negative priorities by absolute value. Run before the
	-- stock ScreenSavers listener (-100), regardless of applet load order.
	table.insert(
		self.listenerHandles,
		Framework:addActionListener("play", self, playAction, -10)
	)
	-- The powered-off clock handles raw IR input inside its window, converts
	-- Play synchronously and queues Pause after waking. No global Play action
	-- is emitted, so intercept the short IR press before it reaches that window.
	table.insert(
		self.listenerHandles,
		Framework:addListener(EVENT_IR_PRESS, function(event)
			if
				jiveMain:getSoftPowerState() == "off"
				and Framework:getAction(event) == "play"
			then
				return playAction()
			end
			return EVENT_UNUSED
		end, -10)
	)
end
