local collectgarbage, io, ipairs, next, os, pcall, setmetatable, tonumber, tostring, type =
	collectgarbage,
	io,
	ipairs,
	next,
	os,
	pcall,
	setmetatable,
	tonumber,
	tostring,
	type

local lfs = require("lfs")
local string = require("string")
local table = require("table")
local RequestHttp = require("jive.net.RequestHttp")
local Resolver = require("applets.StandaloneRadio.Resolver")
local SocketHttp = require("jive.net.SocketHttp")
local Stations = require("applets.StandaloneRadio.Stations")
local UrlTransport = require("applets.StandaloneRadio.UrlTransport")
local Timer = require("jive.ui.Timer")

local okJson, json = pcall(require, "json")
if not okJson then
	json = nil
end
local jnt = jnt

module(...)

local RadioBrowser = {}
RadioBrowser.__index = RadioBrowser

local API_HOST = "all.api.radio-browser.info"
local API_BASE = "http://" .. API_HOST
local USER_AGENT = "StandaloneRadio/0.9.22"
local CACHE_DIR = "/etc/squeezeplay/userpath/StandaloneRadio/cache/stations"

local PAGE_SIZE = 250
local SEARCH_CHUNK_SIZE = 100
local POPULAR_CHUNK_SIZE = 50
local CACHE_MAX_AGE_SECONDS = 86400
local STATION_CACHE_VERSION = 6

local SUPPORTED_CODECS = {
	["aac"] = true,
	["aac+"] = true,
	["ogg"] = true,
	["flac"] = true,
	["flc"] = true,
	["aif"] = true,
	["aiff"] = true,
	["pcm"] = true,
	["mp3"] = true,
}

--- Converts a value to a string and strips surrounding whitespace.
---
---@param value any Value to trim; nil becomes "".
---@return string trimmed Trimmed string.
---@return integer count gsub substitution count (always 1).
local function trim(value)
	return tostring(value or ""):gsub("^%s*(.-)%s*$", "%1")
end
--- Tells whether a Radio Browser flag field is set (1, "1" or true).
---
---@param value any Flag value from the API or cache.
---@return boolean set True when the flag is set.
local function isOne(value)
	return value == 1 or value == "1" or value == true
end

--- Creates every missing directory along an absolute path.
---
---@param path string Absolute directory path.
local function ensureDir(path)
	local current = ""
	for part in string.gmatch(path, "[^/]+") do
		current = current .. "/" .. part
		if not lfs.attributes(current, "mode") then
			lfs.mkdir(current)
		end
	end
end

--- Returns the cache file path prefix for a country.
---
---@param code string ISO country code.
---@return string base Path without extension.
local function cacheBase(code)
	return CACHE_DIR .. "/station-cache-" .. code
end
--- Returns the JSON-lines station cache path for a country.
---
---@param code string ISO country code.
---@return string path Path ending in ".jsonl".
local function dataPath(code)
	return cacheBase(code) .. ".jsonl"
end
--- Returns the cached popular-stations list path for a country.
---
---@param code string ISO country code.
---@return string path Path ending in ".popular.jsonl".
local function popularPath(code)
	return cacheBase(code) .. ".popular.jsonl"
end
--- Returns the cache metadata file path for a country.
---
---@param code string ISO country code.
---@return string path Path ending in ".meta.json".
local function metadataPath(code)
	return cacheBase(code) .. ".meta.json"
end
--- Returns the obsolete single-file JSON cache path for a country.
---
---@param code string ISO country code.
---@return string path Path ending in ".json", removed after a refresh.
local function legacyPath(code)
	return cacheBase(code) .. ".json"
end

--- Tells whether a Radio Browser API item can be played by the radio.
---
--- Requires a name, stationuuid, supported codec, http(s) URL and a passing
--- last check; HLS streams are accepted only for AAC, AAC+ and MP3.
---
---@param item any Decoded station object from the API.
---@return boolean compatible True when the station should be cached.
local function compatible(item)
	if type(item) ~= "table" then
		return false
	end
	local url = trim(item.url_resolved)
	if url == "" then
		url = trim(item.url)
	end
	local scheme = string.lower(string.sub(url, 1, 8))
	return trim(item.name) ~= ""
		and trim(item.stationuuid) ~= ""
		and SUPPORTED_CODECS[string.lower(trim(item.codec))] == true
		and (string.sub(scheme, 1, 7) == "http://" or scheme == "https://")
		and (item.lastcheckok == nil or isOne(item.lastcheckok))
		and (
			not isOne(item.hls)
			or string.lower(trim(item.codec)) == "aac"
			or string.lower(trim(item.codec)) == "aac+"
			or string.lower(trim(item.codec)) == "mp3"
		)
end

--- Converts a Radio Browser item into a normalised station table.
---
---@param item table API item or cache record expanded by recordStation.
---@param countrycode string|nil Country code to store; defaults to the
--- item's countrycode.
---@return table|nil station Station, or nil when normalisation fails.
local function toStation(item, countrycode)
	local url = trim(item.url_resolved)
	if url == "" then
		url = trim(item.url)
	end
	local station = {
		id = "radiobrowser:" .. trim(item.stationuuid),
		stationuuid = trim(item.stationuuid),
		name = trim(item.name),
		url = url,
		favicon = trim(item.favicon),
		source = "radiobrowser",
		codec = trim(item.codec),
		bitrate = tonumber(item.bitrate) or 0,
		hls = isOne(item.hls) or nil,
		clickcount = tonumber(item.clickcount) or 0,
		votes = tonumber(item.votes) or 0,
		countrycode = string.upper(trim(countrycode or item.countrycode)),
		homepage = trim(item.homepage),
		country = trim(item.country),
		language = trim(item.language),
		tags = trim(item.tags),
	}
	return Stations.normalize(station) and station or nil
end

--- Serialises a station into the compact array stored per cache line.
---
---@param station table Station built by toStation.
---@return table record Positional array of station fields.
local function cacheRecord(station)
	return {
		station.stationuuid,
		station.name,
		station.url,
		station.favicon or "",
		station.codec or "",
		station.bitrate or 0,
		station.clickcount or 0,
		station.votes or 0,
		station.hls and 1 or 0,
		station.homepage or "",
		station.country or "",
		station.language or "",
		station.tags or "",
	}
end

--- Rebuilds a station from a compact cache record.
---
---@param record any Decoded cache line (array produced by cacheRecord).
---@param countrycode string Country code of the cache.
---@return table|nil station Station, or nil for invalid records.
local function recordStation(record, countrycode)
	if type(record) ~= "table" then
		return nil
	end
	return toStation({
		stationuuid = record[1],
		name = record[2],
		url = record[3],
		favicon = record[4],
		codec = record[5],
		bitrate = record[6],
		clickcount = record[7],
		votes = record[8],
		lastcheckok = 1,
		hls = record[9] or 0,
		homepage = record[10],
		country = record[11],
		language = record[12],
		tags = record[13],
	}, countrycode)
end

--- Sort comparator ordering stations by lower-case name, then stationuuid.
---
---@param a table First station.
---@param b table Second station.
---@return boolean less True when a sorts before b.
local function sortByName(a, b)
	local an, bn = string.lower(a.name or ""), string.lower(b.name or "")
	return an == bn and (a.stationuuid or "") < (b.stationuuid or "") or an < bn
end

--- Sort comparator ordering by click count, then votes, then name.
---
---@param a table First station.
---@param b table Second station.
---@return boolean more True when a is more popular than b.
local function morePopular(a, b)
	if (a.clickcount or 0) ~= (b.clickcount or 0) then
		return (a.clickcount or 0) > (b.clickcount or 0)
	end
	if (a.votes or 0) ~= (b.votes or 0) then
		return (a.votes or 0) > (b.votes or 0)
	end
	return sortByName(a, b)
end

--- Creates a Jive SocketHttp to a resolved API address with our User-Agent.
---
---@param ip string Resolved IP address.
---@param port integer TCP port.
---@return table http Jive SocketHttp instance.
local function newSocket(ip, port)
	local http = SocketHttp(jnt, ip, port, "StandaloneRadioRadioBrowser")
	--- Returns the extra request headers sent on this socket.
	---
	---@return table headers Header table with the User-Agent.
	http.t_getSendHeaders = function()
		return { ["User-Agent"] = USER_AGENT }
	end
	return http
end

--- Closes a file handle, ignoring nil handles and close errors.
---
---@param file file*|nil File to close.
local function closeFile(file)
	if file then
		pcall(function()
			file:close()
		end)
	end
end

--- Creates a Radio Browser client and ensures the cache directory exists.
---
---@param options table Field log (Jive logger).
---@return table client RadioBrowser instance.
function new(options)
	ensureDir(CACHE_DIR)
	return setmetatable({
		log = options.log,
		refreshes = {},
		resolver = Resolver.new({ log = options.log }),
	}, RadioBrowser)
end

--- Starts an HTTP GET for a URL on an already resolved IP address.
---
--- The socket is stored in self[slot] (default "http"), replacing any
--- previous one. On an invalid URL the sink is called with an error.
---
---@param ip string Resolved IP address.
---@param url string Request URL.
---@param sink fun(body: string|nil, err: string|nil) RequestHttp sink.
---@param headers table|nil Extra request headers; Host is added.
---@param slot string|nil Field name to keep the socket in.
function RadioBrowser:_fetchWithIp(ip, url, sink, headers, slot)
	local target, targetErr = UrlTransport.forRequest(url, self.log)
	if not target then
		sink(nil, targetErr)
		return
	end
	local requestHeaders = headers or {}
	requestHeaders["Host"] = target.hostHeader
	local request =
		RequestHttp(sink, "GET", target.path, { headers = requestHeaders })
	self[slot or "http"] = newSocket(ip, target.port)
	self[slot or "http"]:fetch(request)
end

--- Loads a country's station cache metadata.
---
---@param code string ISO country code.
---@return table|nil directory Fields countrycode, count and path, or nil
--- when no compatible cache exists.
---@return boolean stale True when older than a day (or of unknown age).
---@return string|nil err Reason the cache is unusable.
function RadioBrowser:loadCache(code)
	if not json then
		return nil, false, "JSON support unavailable"
	end
	local file = io.open(metadataPath(code), "rb")
	if not file then
		return nil, false
	end
	local body = file:read("*a")
	file:close()
	local ok, metadata = pcall(function()
		return json.decode(body)
	end)
	if
		not ok
		or type(metadata) ~= "table"
		or metadata.version ~= STATION_CACHE_VERSION
		or metadata.countrycode ~= code
		or not tonumber(metadata.count)
		or not lfs.attributes(dataPath(code), "mode")
	then
		self.log:warn(
			"StandaloneRadio: incompatible station cache country=",
			code
		)
		return nil, false, "incompatible cache"
	end
	local directory = {
		countrycode = code,
		count = tonumber(metadata.count) or 0,
		path = dataPath(code),
	}
	local fetchedAt = tonumber(metadata.fetchedAt) or 0
	local stale = fetchedAt <= 0
		or os.time() - fetchedAt > CACHE_MAX_AGE_SECONDS
	self.log:info(
		"StandaloneRadio: cache load country=",
		code,
		" stations=",
		tostring(directory.count)
	)
	if stale then
		self.log:info("StandaloneRadio: cache stale country=", code)
	end
	return directory, stale
end

--- Writes new cache metadata to a temporary file.
---
--- The caller renames the temporary file together with the data file.
---
---@param code string ISO country code.
---@param count integer Number of cached stations.
---@return string|false temporary Temporary file path, or false on failure.
---@return string|nil err Encode or write error.
function RadioBrowser:_writeMetadata(code, count)
	local ok, body = pcall(function()
		return json.encode({
			version = STATION_CACHE_VERSION,
			countrycode = code,
			fetchedAt = os.time(),
			count = count,
		})
	end)
	if not ok or not body then
		return false, "metadata encode failed"
	end
	local temporary = metadataPath(code) .. ".tmp"
	local file = io.open(temporary, "wb")
	if not file then
		return false, "metadata write failed"
	end
	local written = file:write(body)
	if not file:close() or not written then
		os.remove(temporary)
		return false, "metadata write failed"
	end
	-- The caller renames it together with the data file.
	return temporary
end

--- Calls a function for each valid station in a cache file.
---
--- Undecodable lines are skipped; iteration stops when the callback returns
--- false. Runs a GC step every PAGE_SIZE lines.
---
---@param directory table|nil Cache directory from loadCache or refresh.
---@param callback fun(station: table, lineNumber: integer): boolean|nil
--- Station visitor.
---@return boolean ok False when the cache cannot be opened.
---@return string|nil err Error message.
function RadioBrowser:_forEach(directory, callback)
	if not directory or not directory.path then
		return false, "station cache unavailable"
	end
	local file = io.open(directory.path, "rb")
	if not file then
		return false, "station cache unavailable"
	end
	local lineNumber = 0
	for line in file:lines() do
		lineNumber = lineNumber + 1
		local ok, record = pcall(function()
			return json.decode(line)
		end)
		if ok then
			local station = recordStation(record, directory.countrycode)
			if station and callback(station, lineNumber) == false then
				break
			end
		end
		if lineNumber % PAGE_SIZE == 0 then
			collectgarbage("step", 100)
		end
	end
	file:close()
	return true
end

--- Reads a page of stations from a cache file synchronously.
---
---@param directory table|nil Cache directory with path and countrycode.
---@param offset integer|nil Number of lines to skip (default 0).
---@param limit integer|nil Maximum stations to return (default 100).
---@return table[]|nil stations Stations, or nil when the cache is missing.
---@return string|nil err Error message.
function RadioBrowser:readPage(directory, offset, limit)
	offset = tonumber(offset) or 0
	limit = tonumber(limit) or 100
	if not directory or not directory.path then
		return nil, "station cache unavailable"
	end
	local file = io.open(directory.path, "rb")
	if not file then
		return nil, "station cache unavailable"
	end
	local stations = {}
	local lineNumber = 0
	for line in file:lines() do
		lineNumber = lineNumber + 1
		if lineNumber > offset then
			local ok, record = pcall(function()
				return json.decode(line)
			end)
			if ok then
				local station = recordStation(record, directory.countrycode)
				if station then
					stations[#stations + 1] = station
				end
			end
			if #stations >= limit then
				break
			end
		end
	end
	file:close()
	return stations
end

--- Searches station names in a cache synchronously (case-insensitive).
---
---@param directory table|nil Cache directory.
---@param query string Substring to find; empty returns no stations.
---@param limit integer|nil Maximum matches (default 250).
---@return table[]|nil stations Matches, or nil when the cache is missing.
---@return string|nil err Error message.
function RadioBrowser:search(directory, query, limit)
	local needle = string.lower(trim(query))
	local stations = {}
	if needle == "" then
		return stations
	end
	local ok, err = self:_forEach(directory, function(station)
		if string.find(string.lower(station.name or ""), needle, 1, true) then
			stations[#stations + 1] = station
		end
		return #stations < (tonumber(limit) or 250)
	end)
	return ok and stations or nil, err
end

--- Cancels an asynchronous search: stops its timer and closes its file.
---
--- The search callback is not called.
function RadioBrowser:cancelSearch()
	local request = self.searchRequest
	if not request then
		return
	end
	self.searchRequest = nil
	if request.timer then
		request.timer:stop()
	end
	closeFile(request.file)
end

--- Searches station names in a cache incrementally from a Jive Timer.
---
--- Cancels other scans, then reads SEARCH_CHUNK_SIZE lines every 10 ms and
--- decodes only lines containing the needle. The callback fires once with
--- the matches (or an error) unless the search is cancelled.
---
---@param directory table|nil Cache directory.
---@param query string Substring to find; empty calls back with {}.
---@param limit integer|nil Maximum matches (default 250).
---@param callback fun(stations: table[]|nil, err: string|nil) Result.
---@return boolean started True when a scan started or completed at once.
function RadioBrowser:searchAsync(directory, query, limit, callback)
	self:cancelSearch()
	self:cancelPopular()
	local needle = string.lower(trim(query))
	if needle == "" then
		callback({})
		return true
	end
	if not directory or not directory.path then
		callback(nil, "station cache unavailable")
		return false
	end
	local file = io.open(directory.path, "rb")
	if not file then
		callback(nil, "station cache unavailable")
		return false
	end

	local request = { file = file, matches = {}, scanned = 0 }
	self.searchRequest = request
	limit = tonumber(limit) or 250
	self.log:info(
		"StandaloneRadio: search start query=",
		query,
		" stations=",
		tostring(directory.count or 0)
	)

	--- Ends the search, releases its file and reports the result once.
	---
	---@param err string|nil Error to report instead of the matches.
	local function finish(err)
		if self.searchRequest ~= request then
			return
		end
		self.searchRequest = nil
		if request.timer then
			request.timer:stop()
		end
		closeFile(request.file)
		request.file = nil
		collectgarbage("collect")
		self.log:info(
			"StandaloneRadio: search complete query=",
			query,
			" scanned=",
			tostring(request.scanned),
			" matches=",
			tostring(#request.matches),
			" error=",
			tostring(err or "none")
		)
		callback(err and nil or request.matches, err)
	end

	--- Timer callback that scans the next chunk of cache lines for matches.
	local function processChunk()
		for _ = 1, SEARCH_CHUNK_SIZE do
			local line = request.file:read("*l")
			if not line then
				finish()
				return
			end
			request.scanned = request.scanned + 1
			-- Most rows are rejected before invoking the comparatively expensive JSON decoder.
			if string.find(string.lower(line), needle, 1, true) then
				local ok, record = pcall(function()
					return json.decode(line)
				end)
				local station = ok
						and recordStation(record, directory.countrycode)
					or nil
				if
					station
					and string.find(
						string.lower(station.name or ""),
						needle,
						1,
						true
					)
				then
					request.matches[#request.matches + 1] = station
					if #request.matches >= limit then
						finish()
						return
					end
				end
			end
		end
	end

	request.timer = Timer(10, processChunk)
	request.timer:start()
	return true
end

--- Returns the most popular stations of a cache synchronously.
---
---@param directory table|nil Cache directory.
---@param limit integer|nil Maximum stations (default 100).
---@return table[]|nil stations Stations by popularity, or nil on error.
---@return string|nil err Error message.
function RadioBrowser:popular(directory, limit)
	limit = tonumber(limit) or 100
	local stations = {}
	local ok, err = self:_forEach(directory, function(station)
		self:_addPopular(stations, station, limit)
	end)
	return ok and stations or nil, err
end

--- Inserts a station into a popularity-sorted list capped at limit.
---
---@param stations table[] List kept sorted by morePopular; modified.
---@param station table Candidate station.
---@param limit integer Maximum list length.
function RadioBrowser:_addPopular(stations, station, limit)
	if #stations >= limit and not morePopular(station, stations[#stations]) then
		return
	end
	local position = #stations + 1
	for index, current in ipairs(stations) do
		if morePopular(station, current) then
			position = index
			break
		end
	end
	table.insert(stations, position, station)
	if #stations > limit then
		table.remove(stations)
	end
end

--- Cancels an asynchronous popular scan without calling its callback.
function RadioBrowser:cancelPopular()
	local request = self.popularRequest
	if not request then
		return
	end
	self.popularRequest = nil
	if request.timer then
		request.timer:stop()
	end
	closeFile(request.file)
end

--- Returns the most popular stations, scanning incrementally if needed.
---
--- Uses the precomputed popular list when present (callback fires at once);
--- otherwise cancels other scans and processes POPULAR_CHUNK_SIZE lines
--- every 10 ms from a Jive Timer.
---
---@param directory table|nil Cache directory.
---@param limit integer|nil Maximum stations (default 100).
---@param callback fun(stations: table[]|nil, err: string|nil) Result.
---@return boolean started True when results were or will be delivered.
function RadioBrowser:popularAsync(directory, limit, callback)
	self:cancelPopular()
	self:cancelSearch()
	if not directory or not directory.path then
		callback(nil, "station cache unavailable")
		return false
	end
	local cachedPopular = popularPath(directory.countrycode)
	if lfs.attributes(cachedPopular, "mode") then
		local stations, err = self:readPage({
			path = cachedPopular,
			countrycode = directory.countrycode,
			count = limit,
		}, 0, limit)
		callback(stations, err)
		return stations ~= nil
	end
	local file = io.open(directory.path, "rb")
	if not file then
		callback(nil, "station cache unavailable")
		return false
	end

	local request = { file = file, stations = {}, scanned = 0 }
	self.popularRequest = request
	limit = tonumber(limit) or 100
	self.log:info(
		"StandaloneRadio: popular scan start stations=",
		tostring(directory.count or 0)
	)

	--- Ends the popular scan, releases its file and reports the result once.
	---
	---@param err string|nil Error to report instead of the stations.
	local function finish(err)
		if self.popularRequest ~= request then
			return
		end
		self.popularRequest = nil
		if request.timer then
			request.timer:stop()
		end
		closeFile(request.file)
		request.file = nil
		collectgarbage("collect")
		self.log:info(
			"StandaloneRadio: popular scan complete scanned=",
			tostring(request.scanned),
			" matches=",
			tostring(#request.stations),
			" error=",
			tostring(err or "none")
		)
		callback(err and nil or request.stations, err)
	end

	--- Timer callback that ranks the next chunk of cache lines by popularity.
	local function processChunk()
		for _ = 1, POPULAR_CHUNK_SIZE do
			local line = request.file:read("*l")
			if not line then
				finish()
				return
			end
			request.scanned = request.scanned + 1
			local ok, record = pcall(function()
				return json.decode(line)
			end)
			local station = ok and recordStation(record, directory.countrycode)
				or nil
			if station then
				self:_addPopular(request.stations, station, limit)
			end
		end
	end

	request.timer = Timer(10, processChunk)
	request.timer:start()
	return true
end

--- Writes the precomputed popular-stations cache file atomically.
---
---@param code string ISO country code.
---@param stations table[]|nil Stations to store, most popular first.
---@return boolean ok True when the file was written and renamed.
---@return string|nil err Error message.
function RadioBrowser:_writePopular(code, stations)
	local path = popularPath(code)
	local temporary = path .. ".tmp"
	local file = io.open(temporary, "wb")
	if not file then
		return false, "popular cache write failed"
	end
	for _, station in ipairs(stations or {}) do
		local ok, line = pcall(function()
			return json.encode(cacheRecord(station))
		end)
		if not ok or not line then
			closeFile(file)
			os.remove(temporary)
			return false, "popular cache encode failed"
		end
		file:write(line, "\n")
	end
	file:close()
	if not os.rename(temporary, path) then
		os.remove(temporary)
		return false, "popular cache rename failed"
	end
	return true
end

--- Downloads a country's stations from Radio Browser into the cache.
---
--- Resolves the API host, fetches pages of PAGE_SIZE stations, writes
--- compatible ones as JSON lines to a temporary file and finally swaps in
--- data, metadata and popular files. An empty result keeps the old cache.
---
---@param code string ISO country code.
---@param callback fun(directory: table|nil, err: string|nil) Called once
--- when the refresh finishes or fails (not when already running).
---@param progress fun(count: integer)|nil Called after each page.
---@return boolean started False when already running or failed at once.
function RadioBrowser:refresh(code, callback, progress)
	if self.refreshes[code] then
		return false
	end
	if not json then
		callback(nil, "JSON support unavailable")
		return false
	end
	local temporary = dataPath(code) .. ".tmp"
	local output = io.open(temporary, "wb")
	if not output then
		callback(nil, "station cache write failed")
		return false
	end
	local request = {
		count = 0,
		offset = 0,
		file = output,
		temporaryPath = temporary,
		popular = {},
	}
	self.refreshes[code] = request
	self.log:info("StandaloneRadio: refresh country=", code, " start")

	--- Completes the refresh: closes the file and swaps or discards caches.
	---
	---@param err string|nil Failure reason, or nil on success.
	local function finish(err)
		if self.refreshes[code] ~= request then
			return
		end
		self.refreshes[code] = nil
		local file = request.file
		request.file = nil
		if not err then
			local ok, closed = pcall(function()
				return file:close()
			end)
			if not ok or not closed then
				err = "station cache write failed"
			end
		else
			closeFile(file)
		end
		-- A mirror answering [] must not replace a good cache with an empty one.
		if not err and request.count == 0 then
			err = "Radio Browser returned no stations"
		end
		local metadataTemp, metadataErr
		if not err then
			metadataTemp, metadataErr = self:_writeMetadata(code, request.count)
			if not metadataTemp then
				err = metadataErr
			end
		end
		if err then
			os.remove(request.temporaryPath)
			self.log:warn(
				"StandaloneRadio: refresh country=",
				code,
				" failed: ",
				tostring(err)
			)
			callback(nil, err)
			return
		end
		-- No metadata exists while data and metadata are swapped, so an
		-- interrupted swap loads as "no cache", never as a mismatched count.
		-- The derived popular list is rebuilt from the new data below.
		os.remove(metadataPath(code))
		os.remove(popularPath(code))
		if not os.rename(request.temporaryPath, dataPath(code)) then
			os.remove(request.temporaryPath)
			os.remove(metadataTemp)
			callback(nil, "station cache rename failed")
			return
		end
		if not os.rename(metadataTemp, metadataPath(code)) then
			os.remove(metadataTemp)
			callback(nil, "metadata rename failed")
			return
		end
		local popularSaved, popularErr =
			self:_writePopular(code, request.popular)
		if not popularSaved then
			self.log:warn("StandaloneRadio: ", tostring(popularErr))
		end
		os.remove(legacyPath(code))
		local directory = {
			countrycode = code,
			count = request.count,
			path = dataPath(code),
		}
		self.log:info(
			"StandaloneRadio: refresh complete country=",
			code,
			" stations=",
			tostring(request.count)
		)
		callback(directory)
	end

	--- Requests the next page of stations and processes its JSON body.
	---
	---@param ip string Resolved API address.
	local function fetchPage(ip)
		local path = "/json/stations/search?countrycode="
			.. code
			.. "&hidebroken=true&order=name&reverse=false&offset="
			.. tostring(request.offset)
			.. "&limit="
			.. tostring(PAGE_SIZE)
		self:_fetchWithIp(ip, API_BASE .. path, function(body, err)
			if self.refreshes[code] ~= request then
				return
			end
			if err then
				finish(err)
				return
			end
			-- RequestHttp calls the sink once before the response body is available.
			if body == nil then
				return
			end
			self.log:info(
				"StandaloneRadio: response country=",
				code,
				" offset=",
				tostring(request.offset),
				" bytes=",
				tostring(#body)
			)
			local ok, page = pcall(function()
				return json.decode(body)
			end)
			-- An object (for example an error document) is not a station page.
			if
				not ok
				or type(page) ~= "table"
				or (#page == 0 and next(page) ~= nil)
			then
				finish("invalid JSON")
				return
			end
			local returned = #page
			for _, item in ipairs(page) do
				if compatible(item) then
					local station = toStation(item, code)
					if station then
						local encoded, line = pcall(function()
							return json.encode(cacheRecord(station))
						end)
						if not encoded or not line then
							finish("station cache encode failed")
							return
						end
						if not request.file:write(line, "\n") then
							finish("station cache write failed")
							return
						end
						request.count = request.count + 1
						self:_addPopular(request.popular, station, 100)
					end
				end
			end
			self.log:info(
				"StandaloneRadio: page country=",
				code,
				" offset=",
				tostring(request.offset),
				" count=",
				tostring(returned),
				" total=",
				tostring(request.count)
			)
			if progress then
				progress(request.count)
			end
			page, body = nil, nil
			collectgarbage("collect")
			if returned < PAGE_SIZE then
				finish()
			else
				request.offset = request.offset + PAGE_SIZE
				fetchPage(ip)
			end
		end, { ["Accept"] = "application/json" }, "http")
	end

	local apiTarget, targetErr =
		UrlTransport.forRequest(API_BASE .. "/json/stations/search", self.log)
	if not apiTarget then
		finish(targetErr or "invalid Radio Browser API URL")
		return false
	end
	self.resolver:resolve(apiTarget.host, function(ip)
		if self.refreshes[code] ~= request then
			return
		end
		if not ip then
			finish("DNS failed")
			return
		end
		fetchPage(ip)
	end)
	return true
end

--- Reports a play of a Radio Browser station to the click counter API.
---
--- Fire-and-forget: failures are only logged. Other sources are ignored.
---
---@param station table|nil Station that started playing.
function RadioBrowser:recordClick(station)
	if
		not station
		or station.source ~= "radiobrowser"
		or not station.stationuuid
		or station.stationuuid == ""
	then
		return
	end
	local clickUrl = API_BASE .. "/json/url/" .. station.stationuuid
	local target = UrlTransport.forRequest(clickUrl, self.log)
	if not target then
		return
	end
	self.resolver:resolve(target.host, function(ip)
		if not ip then
			self.log:warn("StandaloneRadio: Radio Browser click DNS failed")
			return
		end
		self:_fetchWithIp(ip, clickUrl, function(_, err)
			if err then
				self.log:warn(
					"StandaloneRadio: Radio Browser click failed: ",
					tostring(err)
				)
			end
		end, { ["Accept"] = "application/json" }, "clickHttp")
	end)
end
