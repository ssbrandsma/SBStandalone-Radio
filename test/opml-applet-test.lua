-- Exercise the real applet UI adapter with simulated Jive windows/events.
local f =
	assert(io.open("applet/StandaloneRadio/StandaloneRadioApplet.lua", "rb"))
local source = f:read("*a")
f:close()
OpmlNavigator = dofile("applet/StandaloneRadio/OpmlNavigator.lua")
EVENT_WINDOW_INACTIVE, EVENT_WINDOW_POP, EVENT_WINDOW_ACTIVE = 1, 2, 3
local windows, pending = {}, {}
--- Global Jive Window double that records windows in windows.
---@param _ table Window class (unused).
---@param title string Window title.
---@return table window Fake window with addWidget and addListener.
Window = function(_, title)
	local window = {
		title = title,
		listeners = {},
		--- Stores the menu added to the fake window.
		---@param self table Fake window.
		---@param menu table Widget (fake SimpleMenu).
		addWidget = function(self, menu)
			self.menu = menu
		end,
		--- Registers a window event listener by event constant.
		---@param self table Fake window.
		---@param event integer EVENT_WINDOW_* constant.
		---@param callback function Listener the test invokes.
		addListener = function(self, event, callback)
			self.listeners[event] = callback
		end,
	}
	windows[#windows + 1] = window
	return window
end
SimpleMenu = setmetatable({ itemComparatorWeightAlpha = function() end }, {
	--- Constructs a fake SimpleMenu when SimpleMenu(...) is called.
	---@return table menu Fake menu that stores its items.
	__call = function()
		return {
			--- No-op comparator setter.
			setComparator = function() end,
			--- Stores the menu items for the test to inspect and activate.
			---@param self table Fake menu.
			---@param items table[] Menu items.
			setItems = function(self, items)
				self.items = items
			end,
			--- No-op relayout.
			reLayout = function() end,
		}
	end,
})
log = { warn = function() end }
--- Builds a fake OPML client for a provider id.
---@param id string Provider id used in URLs and mapped stations.
---@return table client Fake client whose fetches are queued in pending.
local function client(id)
	return {
		--- Returns the provider's root directory URL.
		---@return string url "<id>-root".
		rootUrl = function()
			return id .. "-root"
		end,
		--- Returns the provider's search URL template.
		---@return string url Template containing {QUERY}.
		searchUrl = function()
			return id .. "-search?query={QUERY}"
		end,
		--- Maps an OPML entry to a station tagged with the provider id.
		---@param _ table Client (unused).
		---@param entry table OPML entry with title and url.
		---@return table station Station table.
		toStation = function(_, entry)
			return {
				name = entry.title,
				url = entry.url,
				provider = id,
				source = id,
			}
		end,
		--- Queues a directory fetch in pending for the test to answer.
		---@param _ table Client (unused).
		---@param url string Directory URL.
		---@param callback function Result callback, invoked by the test.
		---@return function cancel Marks the queued request as cancelled.
		fetchDirectory = function(_, url, callback)
			local request = { url = url, callback = callback }
			pending[#pending + 1] = request
			return function()
				request.cancelled = true
			end
		end,
	}
end
local rf, tune = client("radiofeeds"), client("tunein")
local applet = {
	radioFeeds = rf,
	opmlClients = { radiofeeds = rf, tunein = tune },
	--- Identity localization stub.
	---@param _ table Applet (unused).
	---@param token string String token.
	---@return string token The token unchanged.
	string = function(_, token)
		return token
	end,
	--- Records the station that would be played.
	---@param self table Applet stub.
	---@param station table Station to play.
	_playStation = function(self, station)
		self.played = station
	end,
	--- Records the station whose action menu would be shown.
	---@param self table Applet stub.
	---@param station table Station.
	_showOpmlStationActions = function(self, station)
		self.actions = station
	end,
	--- Fails the test: no popup is expected.
	_showPopup = function()
		error("unexpected popup")
	end,
	--- Builds playable menu items for stations.
	---@param self table Applet stub.
	---@param stations table[] Stations to list.
	---@return table[] items Menu items whose callbacks play the station.
	_stationItems = function(self, stations)
		local items = {}
		for _, station in ipairs(stations) do
			local selected = station
			items[#items + 1] = {
				text = selected.name,
				--- Plays the station captured for this menu item.
				callback = function()
					self:_playStation(selected)
				end,
			}
		end
		return items
	end,
	--- Shows a window, firing INACTIVE on the current one and ACTIVE on the
	--- new.
	---@param self table Applet stub.
	---@param window table Fake window to show.
	tieAndShowWindow = function(self, window)
		if self.current then
			self.current.listeners[EVENT_WINDOW_INACTIVE]()
		end
		self.current = window
		window.listeners[EVENT_WINDOW_ACTIVE]()
	end,
	--- Fake search keyboard: deactivates the current window and stores the
	--- submit and cancel callbacks for the test.
	---@param self table Applet stub.
	---@param entry table Search entry (unused).
	---@param submit function Called with the query URL.
	---@param cancel function Called when the keyboard is dismissed.
	_showOpmlSearchInput = function(self, entry, submit, cancel)
		if self.current then
			self.current.listeners[EVENT_WINDOW_INACTIVE]()
		end
		self.searchSubmit = submit
		self.searchCancel = cancel
	end,
}
assert(
	(loadstring or load)(
		assert(
			source:match(
				"(function _getOpmlNavigator.-)function _showOpmlSearchInput"
			)
		)
	)
)()
applet._getOpmlNavigator = _getOpmlNavigator
local nav = applet:_getOpmlNavigator("tunein")
nav:open(tune:rootUrl(), "TuneIn")
pending[1].callback({
	children = {
		{
			type = "audio",
			title = "1 Vallei",
			url = "https://example.com/resolver",
		},
	},
})
local row = windows[1].menu.items[2]
row.cmCallback()
assert(applet.actions.provider == "tunein")
row.callback()
assert(applet.played.name == "1 Vallei")
windows[1].menu.items[1].callback()
applet.searchSubmit("tunein-search?query=Vallei")
assert(pending[2].url == "tunein-search?query=Vallei")
pending[2].callback({
	children = {
		{ type = "audio", title = "Found", url = "https://example.com/found" },
	},
})
windows[2].menu.items[1].callback()
assert(applet.played.name == "Found")
nav:search()
local stale = applet.searchSubmit
applet.searchCancel()
stale("late")
assert(#pending == 2)
nav:open("slow", "Slow")
applet:_getOpmlNavigator("radiofeeds")
assert(pending[3].cancelled and next(nav.contexts) == nil)
pending[3].callback({
	children = {
		{ type = "audio", title = "Stale", url = "https://example.com/stale" },
	},
})
assert(applet.played.name == "Found")
print(
	"Applet OPML UI adapter: search keyboard lifetime, station actions/playback and provider switching passed"
)

Stations = {
	--- Returns a station's display name.
	---@param station table Station.
	---@return string name station.name.
	displayName = function(station)
		return station.name
	end,
}
--- No-op info logger global used by the extracted applet code.
_logInfo = function() end
assert(
	(loadstring or load)(
		assert(
			source:match(
				"(function _renderUserStations.-)function userStationsMenu"
			)
		)
	)
)()
local custom = client("custom")
applet.opmlClients.custom = custom
applet.userStations = {
	--- Returns the user's saved stations: one OPML directory and one station.
	---@return table[] stations User station entries.
	reload = function()
		return {
			{
				id = "dir",
				type = "opml",
				name = "My Directory",
				url = "https://example.org/root.opml",
			},
			{
				id = "station",
				type = "station",
				name = "Direct",
				url = "https://example.org/live",
			},
		}
	end,
}
applet.presetStore = {
	--- Returns an empty favourites list.
	---@return table favorites Empty table.
	getFavorites = function()
		return {}
	end,
}
--- Reports no custom icon for any item.
---@return nil icon Always nil.
applet._customItemIcon = function()
	return nil
end
applet.userStationsMenuWidget = SimpleMenu("menu")
_renderUserStations(applet)
assert(#applet.userStationsMenuWidget.items == 2)
applet.userStationsMenuWidget.items[2].callback()
assert(applet.played.name == "Direct")
applet.userStationsMenuWidget.items[1].callback()
assert(pending[#pending].url == "https://example.org/root.opml")
pending[#pending].callback({
	children = {
		{
			type = "directory",
			title = "Nested",
			children = {
				{
					type = "audio",
					title = "Nested Station",
					url = "https://example.org/nested.mp3",
				},
			},
		},
	},
})
applet.current.menu.items[1].callback()
applet.current.menu.items[1].callback()
assert(
	applet.played.name == "Nested Station"
		and applet.played.provider == "custom"
)
print(
	"My Radio Stations mixed directory/station menu opens generic OPML navigation and shared playback"
)
