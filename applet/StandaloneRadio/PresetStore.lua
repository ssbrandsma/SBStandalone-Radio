local ipairs, setmetatable, tonumber, tostring, type =
	ipairs, setmetatable, tonumber, tostring, type

local Stations = require("applets.StandaloneRadio.Stations")

module(...)

local PresetStore = {}
PresetStore.__index = PresetStore

--- Copies the persistable fields of a station into a new preset table.
---
--- Copies a whitelist of provider metadata (strings capped at 128 chars).
--- Resolver-backed stations (not podcast episodes) are saved with their
--- resolverUrl as url so they are re-resolved on playback. The copy is
--- normalised with Stations.normalize.
---
---@param station table Station to copy.
---@param preset integer|nil Preset slot number to record, or nil.
---@return table copy New station table suitable for settings storage.
local function clonePreset(station, preset)
	local copy = {
		id = station.id,
		stationuuid = station.stationuuid,
		name = station.name,
		nameToken = station.nameToken,
		url = station.url,
		favicon = station.favicon or station.remoteLogo,
		logo = station.logo,
		logoPath = station.logoPath,
		remoteLogo = station.remoteLogo,
		source = station.source or "user",
		codec = station.codec,
		hls = station.hls,
		bitrate = station.bitrate,
		playlistUrl = station.playlistUrl,
		countrycode = station.countrycode,
		preset = preset,
		provider = station.provider,
		providerId = station.providerId,
		episode = station.episode,
		episodeTitle = station.episodeTitle,
		podcast = station.podcast,
		duration_ms = station.duration_ms,
		enclosureType = station.enclosureType,
		enclosureLength = station.enclosureLength,
		guid = station.guid,
		pubDate = station.pubDate,
		episodeNumber = station.episodeNumber,
		language = station.language,
		resolverUrl = station.resolverUrl,
		declaredCodec = station.declaredCodec,
		declaredFormats = station.declaredFormats,
		description = station.description,
		genre = station.genre,
		homepage = station.homepage,
	}
	if station.providerMetadata then
		copy.providerMetadata = {}
		for _, key in ipairs({
			"guide_id",
			"preset_id",
			"now_playing_id",
			"show_id",
			"reliability",
			"item",
		}) do
			local value = station.providerMetadata[key]
			if type(value) == "string" then
				copy.providerMetadata[key] = value:sub(1, 128)
			end
		end
	end
	if station.resolverUrl and not station.episode then
		copy.url = station.resolverUrl
		copy.playlistUrl = station.resolverUrl
		copy.hls = nil
		copy.requiresResolution = station.provider == "tunein"
	end
	Stations.normalize(copy)
	return copy
end

--- Creates a preset store backed by the applet settings table.
---
--- Runs the defaults migration immediately, which may write settings.
---
---@param options table Fields applet (Jive applet), log and settings.
---@return table store PresetStore instance.
function new(options)
	local store = setmetatable({
		applet = options.applet,
		log = options.log,
		settings = options.settings,
	}, PresetStore)
	store:_migrateDefaults()
	return store
end

--- Initialises or migrates settings.presets.
---
--- Creates an empty preset table when none exists; otherwise removes retired
--- "builtin" presets from slots 1-6. Stores settings when anything changed.
function PresetStore:_migrateDefaults()
	if self.settings.presets then
		local changed = false
		for i = 1, 6 do
			local preset = self.settings.presets[i]
				or self.settings.presets[tostring(i)]
			if preset and preset.source == "builtin" then
				self.settings.presets[i] = nil
				self.settings.presets[tostring(i)] = nil
				changed = true
			end
		end
		if changed then
			self.applet:storeSettings()
			self.log:info("StandaloneRadio: removed retired built-in presets")
		end
		return
	end

	self.settings.presets = {}
	self.applet:storeSettings()
	self.log:info("StandaloneRadio: initialized empty presets")
end

--- Returns the saved preset in a slot, normalised and validated.
---
--- Accepts numeric or string slot keys, sets preset.preset to the number and
--- logs a warning when the saved entry fails validation.
---
---@param number integer Preset slot (1-6).
---@return table|nil preset Saved station, or nil when empty or invalid.
function PresetStore:getPreset(number)
	local preset = self.settings.presets
		and (
			self.settings.presets[number]
			or self.settings.presets[tostring(number)]
		)
	if not preset then
		return nil
	end

	preset.preset = number
	local ok = Stations.normalize(preset)
	if not ok then
		self.log:warn(
			"StandaloneRadio: invalid saved preset ",
			tostring(number)
		)
		return nil
	end
	return preset
end

--- Returns the station to resume at startup.
---
--- Uses settings.lastStation when valid, else the preset in
--- settings.lastPreset (default slot 1).
---
---@return table|nil station Station to play, or nil when none is available.
function PresetStore:getLastStation()
	local station = self.settings.lastStation
	if station and Stations.normalize(station) then
		return station
	end
	return self:getPreset(self.settings.lastPreset or 1)
end

--- Records a copy of the station as settings.lastStation.
---
--- Only updates the in-memory settings; it does not call storeSettings.
---
---@param station table Station that started playing.
function PresetStore:rememberStation(station)
	self.settings.lastStation = clonePreset(station, station.preset)
end

--- Saves a copy of a station into a preset slot and stores settings.
---
---@param number integer|string Preset slot (1-6).
---@param station table Station to save.
---@return table|false saved Saved copy, or false for an invalid slot/station.
function PresetStore:assign(number, station)
	number = tonumber(number)
	if not number or number < 1 or number > 6 or not station then
		return false
	end

	local saved = clonePreset(station, number)
	self.settings.presets[number] = saved
	self.applet:storeSettings()
	self.log:info("StandaloneRadio: preset ", tostring(number), " saved")
	return saved
end

-- Provider favorites share the existing applet settings store with presets.
--- Adds or replaces a provider station in settings.favorites.
---
--- Entries match on id and provider. At most 100 favorites are kept; new
--- entries beyond that are rejected. Stores settings on success.
---
---@param station table Station with a provider field.
---@return boolean saved True when the favorite was added or updated.
function PresetStore:saveFavorite(station)
	if not station or not station.provider then
		return false
	end
	local favorites = self.settings.favorites or {}
	for index, item in ipairs(favorites) do
		if item.id == station.id and item.provider == station.provider then
			favorites[index] = clonePreset(station)
			self.settings.favorites = favorites
			self.applet:storeSettings()
			return true
		end
	end
	if #favorites >= 100 then
		return false
	end
	favorites[#favorites + 1] = clonePreset(station)
	self.settings.favorites = favorites
	self.applet:storeSettings()
	return true
end
--- Returns up to 100 valid favorites from settings.
---
--- Invalid entries are skipped; valid ones are normalised in place.
---
---@return table[] favorites List of favorite station tables.
function PresetStore:getFavorites()
	local result = {}
	for index, station in ipairs(self.settings.favorites or {}) do
		if index > 100 then
			break
		end
		if Stations.normalize(station) then
			result[#result + 1] = station
		end
	end
	return result
end

--- Copies a station's new logo fields into matching presets.
---
--- Presets in slots 1-6 match on stationuuid or id; favicon, remoteLogo and
--- logoPath are updated and settings are stored when any preset changed.
---
---@param station table Station carrying updated logo fields.
function PresetStore:updateLogo(station)
	if not station or not self.settings.presets then
		return
	end

	local changed = false
	for i = 1, 6 do
		local preset = self.settings.presets[i]
			or self.settings.presets[tostring(i)]
		if
			preset
			and (
				(
					station.stationuuid
					and preset.stationuuid == station.stationuuid
				) or (station.id and preset.id == station.id)
			)
		then
			preset.favicon = station.favicon
				or station.remoteLogo
				or preset.favicon
			preset.remoteLogo = station.remoteLogo
				or station.favicon
				or preset.remoteLogo
			preset.logoPath = station.logoPath or preset.logoPath
			changed = true
			self.log:info(
				"StandaloneRadio: preset ",
				tostring(i),
				" logo updated"
			)
		end
	end
	if changed then
		self.applet:storeSettings()
	end
end
