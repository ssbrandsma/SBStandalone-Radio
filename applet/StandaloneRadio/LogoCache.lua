local io, os, pcall, setmetatable, tonumber, tostring, type =
	io, os, pcall, setmetatable, tonumber, tostring, type
local pairs, ipairs, require = pairs, ipairs, require

local lfs = require("lfs")
local string = require("string")

local Process = require("jive.net.Process")
local Resolver = require("applets.StandaloneRadio.Resolver")
local UrlTransport = require("applets.StandaloneRadio.UrlTransport")

local jnt = jnt

module(...)

local LogoCache = {}
LogoCache.__index = LogoCache

local CACHE_DIR = "/etc/squeezeplay/userpath/StandaloneRadio/cache/logos"
local MAX_BYTES = 512 * 1024
local MAX_FILES = 100
local NEGATIVE_TTL = 3600
local MAX_LISTENERS = 16
local FETCH_TIMEOUT_MS = 30000

--- Strips leading and trailing whitespace from a value's string form.
---
---@param value any Value to trim; nil becomes "".
---@return string trimmed Trimmed text.
---@return integer count Number of gsub substitutions (from gsub).
local function trim(value)
	return tostring(value or ""):gsub("^%s*(.-)%s*$", "%1")
end

--- Validates a station UUID for use as a cache file name.
---
---@param value any Candidate identifier.
---@return string|nil uuid Trimmed value when it only contains letters,
---  digits and hyphens, otherwise nil.
local function sanitize(value)
	value = trim(value)
	if string.match(value, "^[%w%-]+$") then
		return value
	end
	return nil
end

--- Quotes a value as a single-quoted POSIX shell word.
---
---@param value any Value to quote (converted with tostring).
---@return string quoted Shell-safe quoted string.
local function shellQuote(value)
	return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

--- Creates every missing directory along an absolute path (mkdir -p).
---
--- mkdir errors are ignored.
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

--- Tells whether a string looks like an http(s) URL with a plain host.
---
---@param url string URL to test.
---@return boolean http True when the URL matches http(s)://host[:port].
local function isHttpUrl(url)
	return string.match(url, "^https?://[%w%.%-]+[:%d]*/?.*") ~= nil
end

--- Reads the first bytes of a file.
---
---@param path string File to read.
---@param count integer Maximum number of bytes.
---@return string|nil data Bytes read, or nil when the file cannot be opened
---  (or is empty).
local function firstBytes(path, count)
	local file = io.open(path, "rb")
	if not file then
		return nil
	end
	local data = file:read(count)
	file:close()
	return data
end

--- Detects whether a file is a PNG or JPEG from its magic bytes.
---
---@param path string Image file to inspect.
---@return string|nil ext "png" or "jpg", or nil for other or unreadable
---  files.
local function detectFormat(path)
	local data = firstBytes(path, 12)
	if not data then
		return nil
	end
	if string.sub(data, 1, 8) == "\137PNG\r\n\026\n" then
		return "png"
	end
	if string.sub(data, 1, 3) == "\255\216\255" then
		return "jpg"
	end
	return nil
end

--- Builds the cache file path for a station UUID and extension.
---
---@param uuid string Sanitised station UUID.
---@param ext string File extension ("png", "jpg", "url", "url.tmp").
---@return string path Absolute path inside the logo cache directory.
local function cachedPath(uuid, ext)
	return CACHE_DIR .. "/" .. uuid .. "." .. ext
end

--- Creates a station logo cache and ensures its directory exists.
---
---@param options table Fields: applet (StandaloneRadio applet, used for
---  baseNowPlaying and streamPlayer), log, clock (optional, default
---  os.time), logoSearchClient (optional OpmlClient for name lookups) and
---  httpsProxyStatus (optional HttpsProxyStatus).
---@return table cache New LogoCache instance.
function new(options)
	ensureDir(CACHE_DIR)
	return setmetatable({
		applet = options.applet,
		log = options.log,
		active = {},
		pending = {},
		negative = {},
		clock = options.clock or os.time,
		logoSearchClient = options.logoSearchClient,
		resolver = Resolver.new({ log = options.log }),
		httpsProxyStatus = options.httpsProxyStatus,
	}, LogoCache)
end

--- Finds an already cached logo for a station, preferring PNG over JPEG.
---
---@param uuid string Sanitised station UUID.
---@return string|nil path Cached image path, or nil when none exists.
function LogoCache:_knownPath(uuid)
	local png = cachedPath(uuid, "png")
	if lfs.attributes(png, "mode") == "file" then
		return png
	end
	local jpg = cachedPath(uuid, "jpg")
	if lfs.attributes(jpg, "mode") == "file" then
		return jpg
	end
	return nil
end

--- Deletes the oldest cached logos beyond 100 files, with their .url files.
---
--- Runs asynchronously through a shell Process; output is discarded.
function LogoCache:_prune()
	local command = "ls -1t "
		.. shellQuote(CACHE_DIR)
		.. "/*.png "
		.. shellQuote(CACHE_DIR)
		.. "/*.jpg 2>/dev/null | tail -n +"
		.. tostring(MAX_FILES + 1)
		.. ' | while read f; do rm -f "$f" "${f%.*}.url"; done'
	Process(jnt, command):read(function() end)
end

--- Validates a downloaded temp file and moves it into the cache.
---
--- Rejects empty, oversized (over 512 KiB), truncated or non-PNG/JPEG
--- files. On success replaces any older PNG/JPEG for the UUID, sets
--- station.logoPath (and station.favicon from remoteLogo when unset),
--- prunes the cache and calls callback with the path; otherwise removes
--- the temp file and calls callback(nil).
---
---@param station table Station owning the logo (uses stationuuid and id).
---@param tempPath string Temporary file holding the downloaded image.
---@param callback fun(path: string|nil) Completion callback.
---@param expected integer|nil Expected size in bytes, if known.
function LogoCache:_finishDownload(station, tempPath, callback, expected)
	local uuid = sanitize(station.stationuuid)
	local size = tonumber(lfs.attributes(tempPath, "size")) or 0
	if size <= 0 or size > MAX_BYTES or (expected and size ~= expected) then
		os.remove(tempPath)
		self.log:warn(
			"StandaloneRadio: favicon download failed for ",
			tostring(station.id),
			" size=",
			tostring(size)
		)
		callback(nil)
		return
	end

	local ext = detectFormat(tempPath)
	if not ext then
		os.remove(tempPath)
		self.log:warn("StandaloneRadio: unsupported station logo format")
		callback(nil)
		return
	end

	local path = cachedPath(uuid, ext)
	-- _knownPath prefers PNG; never leave an older image of the other format.
	os.remove(cachedPath(uuid, "png"))
	os.remove(cachedPath(uuid, "jpg"))
	local ok = os.rename(tempPath, path)
	if not ok then
		os.remove(tempPath)
		self.log:warn(
			"StandaloneRadio: favicon cache write failed for ",
			tostring(station.id)
		)
		callback(nil)
		return
	end

	station.favicon = station.favicon or station.remoteLogo
	station.logoPath = path
	self.log:info("StandaloneRadio: logo cached ", path)
	self:_prune()
	callback(path)
end

--- Downloads a logo URL into the temp file and caches it.
---
--- Uses UrlTransport.fetch (512 KiB, 30 s). An SVG response (by MIME type
--- or a leading "<") is retried once through the Standalone Base renderer.
--- Proxy transport errors are reported to httpsProxyStatus. Clears
--- self.active[uuid] when the request completes or cannot start.
---
---@param station table Station owning the logo.
---@param uuid string Sanitised station UUID.
---@param url string Logo URL to fetch.
---@param tempPath string Temporary file to write the body to.
---@param callback fun(path: string|nil) Called once with the cached path
---  or nil on failure.
---@param svgRetry boolean|nil True on the rendered-SVG retry.
function LogoCache:_download(station, uuid, url, tempPath, callback, svgRetry)
	local trace = UrlTransport.beginTrace
		and UrlTransport.beginTrace("logo:" .. tostring(station.id), url)
	if trace then
		local original = callback
		--- Records the cache outcome in the trace before calling the caller.
		---
		---@param path string|nil Cached path, or nil on failure.
		---@return any result Whatever the original callback returns.
		callback = function(path)
			trace:result(path and "decoded and cached" or "logo unavailable")
			return original(path)
		end
	end
	local target, targetErr = UrlTransport.forRequest(url, self.log)
	if not target then
		if trace then
			trace:finish(targetErr)
		end
		self.active[uuid] = nil
		self.log:warn(
			"StandaloneRadio: favicon transport failed: ",
			tostring(targetErr)
		)
		callback(nil)
		return
	end
	-- Bounded: empty bodies, redirects, stalls and endless resources all finish.
	UrlTransport.fetch(url, {
		log = self.log,
		resolver = self.resolver,
		maxBytes = MAX_BYTES,
		timeoutMs = FETCH_TIMEOUT_MS,
		accept = "image/png,image/jpeg,*/*",
		name = "StandaloneRadioLogo",
		userAgent = "StandaloneRadio/0.9.22",
		trace = trace,
	}, function(body, err, info)
		self.active[uuid] = nil
		if err or type(body) ~= "string" or #body == 0 then
			if trace then
				trace:finish(err or "empty response")
			end
			if err and info.proxied and self.httpsProxyStatus then
				self.httpsProxyStatus:transportFailed(url)
			end
			self.log:warn(
				"StandaloneRadio: favicon download failed ",
				tostring(err or "invalid size")
			)
			callback(nil)
			return
		end
		-- MIME-less SVG endpoints can be recognized as XML and retried once.
		-- The native service validates/renders the content; Lua does not parse it.
		local svgMime = false
		for name, value in pairs(info.headers or {}) do
			if
				tostring(name):lower() == "content-type"
				and tostring(value):lower():match("^image/svg%+xml")
			then
				svgMime = true
			end
		end
		if not svgRetry and (svgMime or body:match("^%s*<")) then
			local rendered = UrlTransport.renderSvgUrl(url, "image/svg+xml")
			if rendered and rendered ~= url then
				self.active[uuid] = true
				self:_download(
					station,
					uuid,
					rendered,
					tempPath,
					callback,
					true
				)
				return
			end
		end
		local file = io.open(tempPath, "wb")
		if not file then
			callback(nil)
			return
		end
		local written = file:write(body)
		local closed = file:close()
		if not written or not closed then
			os.remove(tempPath)
			self.log:warn(
				"StandaloneRadio: favicon temp write failed for ",
				tostring(station.id)
			)
			callback(nil)
			return
		end
		self:_finishDownload(station, tempPath, callback, #body)
	end)
end

--- Copies a user station's local logo file into the cache.
---
--- Rejects missing, empty or oversized files with callback(nil).
---
---@param station table User station with localLogoPath.
---@param tempPath string Temporary file to copy into before validation.
---@param callback fun(path: string|nil) Completion callback.
function LogoCache:_cacheLocal(station, tempPath, callback)
	local file = io.open(station.localLogoPath, "rb")
	if not file then
		callback(nil)
		return
	end
	local body = file:read(MAX_BYTES + 1)
	file:close()
	if type(body) ~= "string" or #body == 0 or #body > MAX_BYTES then
		self.log:warn(
			"StandaloneRadio: local station logo is empty or too large id=",
			tostring(station.id)
		)
		callback(nil)
		return
	end
	local output = io.open(tempPath, "wb")
	if not output then
		callback(nil)
		return
	end
	local written = output:write(body)
	local closed = output:close()
	if not written or not closed then
		os.remove(tempPath)
		callback(nil)
		return
	end
	self:_finishDownload(station, tempPath, callback, #body)
end

--- Validates a candidate logo URL.
---
--- Rejects non-http(s) URLs, URLs over 4096 bytes or with whitespace or
--- control characters, .ico icons and TuneIn's s0q.png placeholder.
---
---@param url any Candidate URL.
---@return string|nil url The URL when usable, otherwise nil.
local function imageUrl(url)
	if
		type(url) ~= "string"
		or not isHttpUrl(url)
		or #url > 4096
		or url:find("[%c%s]")
	then
		return nil
	end
	local path = url:lower():match("^[^?#]+") or ""
	if path:match("%.ico$") then
		return nil
	end
	if
		path:match(
			"^https?://cdn%-radiotime%-logos%.tunein%.com:?%d*/s0q%.png$"
		)
	then
		return nil
	end
	return url
end

--- Picks the logo of the single station in an OPML result whose name
--- matches exactly (case-insensitive).
---
--- Walks at most 1000 entries, ignoring episodes and non-station items.
---
---@param directory table|nil OPML directory with nested children.
---@param name string Station name to match.
---@return string|nil image Usable image URL of the unique match.
---@return string|nil reason Why no image was chosen.
local function exactLogo(directory, name)
	local matches, candidate, visited = 0, nil, 0
	--- Recursively counts exact station matches and keeps the last image.
	---
	---@param entries table|nil OPML entries to scan.
	local function collect(entries)
		for _, entry in ipairs(entries or {}) do
			visited = visited + 1
			if visited > 1000 then
				return
			end
			local text = entry.metadata and entry.metadata.text
			if
				entry.type == "audio"
				and entry.item == "station"
				and not entry.episode
				and type(text) == "string"
				and text:lower() == name:lower()
			then
				matches = matches + 1
				candidate = imageUrl(entry.image) -- Never substitute a website icon.
			end
			if entry.children then
				collect(entry.children)
			end
		end
	end
	collect(directory and directory.children)
	if visited > 1000 then
		return nil, "result limit"
	end
	if matches > 1 then
		return nil, "ambiguous exact matches"
	end
	if matches == 0 then
		return nil, "no exact station match"
	end
	if not candidate then
		return nil, "exact match has no usable image or has a placeholder"
	end
	return candidate
end

--- Records a failed logo lookup so it is not retried for an hour.
---
--- Drops expired entries and, when 100 entries are live, evicts the
--- oldest to make room.
---
---@param uuid string Sanitised station UUID.
function LogoCache:_rememberFailure(uuid)
	local now, count, oldest, oldestTime = self.clock(), 0
	for key, timestamp in pairs(self.negative) do
		if now < timestamp or now - timestamp >= NEGATIVE_TTL then
			self.negative[key] = nil
		else
			count = count + 1
			if not oldestTime or timestamp < oldestTime then
				oldest, oldestTime = key, timestamp
			end
		end
	end
	if not self.negative[uuid] and count >= MAX_FILES then
		self.negative[oldest] = nil
	end
	self.negative[uuid] = now
end

--- Searches TuneIn by station name for a logo when none was supplied.
---
--- Lazily creates a TuneIn OpmlClient when none was injected. Episodes,
--- blank names and names over 256 bytes are skipped.
---
---@param station table Station to look up (uses name and stationuuid).
---@param callback fun(image: string|nil) Called with the matched image URL
---  or nil when lookup is unavailable, fails or is ambiguous.
function LogoCache:_lookupLogo(station, callback)
	local name = trim(station.name)
	if name == "" or #name > 256 or station.episode then
		callback(nil)
		return
	end
	if not self.logoSearchClient then
		local ok, client = pcall(function()
			local OpmlClient = require("applets.StandaloneRadio.OpmlClient")
			local Providers = require("applets.StandaloneRadio.OpmlProviders")
			return OpmlClient.new({
				log = self.log,
				httpsProxyStatus = self.httpsProxyStatus,
				provider = Providers.get("tunein"),
			})
		end)
		if not ok then
			self.log:warn(
				"StandaloneRadio: logo lookup unavailable: ",
				tostring(client)
			)
			callback(nil)
			return
		end
		self.logoSearchClient = client
	end
	local query = name:gsub("([^A-Za-z0-9%-_%.~])", function(c)
		return string.format("%%%02X", c:byte())
	end)
	local url = self.logoSearchClient:searchUrl():gsub("{QUERY}", function()
		return query
	end)
	self.log:info(
		"StandaloneRadio: logo lookup station=",
		name,
		" uuid=",
		station.stationuuid
	)
	self.logoSearchClient:fetchDirectory(url, function(directory, err)
		if not directory then
			self.log:warn(
				"StandaloneRadio: logo lookup failed: ",
				tostring(err)
			)
			callback(nil)
			return
		end
		local image, reason = exactLogo(directory, name)
		if not image then
			self.log:info(
				"StandaloneRadio: logo lookup rejected station=",
				name,
				" reason=",
				reason
			)
			callback(nil)
			return
		end
		self.log:info(
			"StandaloneRadio: logo lookup matched station=",
			name,
			" image=",
			UrlTransport.redact(image)
		)
		callback(image)
	end)
end

-- Keep the discovered URL with the image: native Now Playing publishes HTTP
-- artwork URLs, not private Lua cache paths. This also survives a Jive restart.
--- Reads the source URL stored next to a cached logo.
---
---@param uuid string Sanitised station UUID.
---@return string|nil url Remembered image URL when present and valid.
function LogoCache:_cachedUrl(uuid)
	local file = io.open(cachedPath(uuid, "url"), "rb")
	if not file then
		return nil
	end
	local url = file:read(4097)
	file:close()
	return imageUrl(url)
end

--- Atomically stores a logo's source URL in the cache (<uuid>.url).
---
--- Invalid URLs are ignored; write failures are logged.
---
---@param uuid string Sanitised station UUID.
---@param url string|nil Source URL of the cached image.
function LogoCache:_rememberUrl(uuid, url)
	if not imageUrl(url) then
		return
	end
	local temp = cachedPath(uuid, "url.tmp")
	local file = io.open(temp, "wb")
	if not file then
		return
	end
	local ok = file:write(url)
	local closed = file:close()
	if not ok or not closed or not os.rename(temp, cachedPath(uuid, "url")) then
		os.remove(temp)
		self.log:warn("StandaloneRadio: logo URL cache write failed ", uuid)
	end
end

--- Delivers a logo result to one waiting caller.
---
--- On success sets station.logoPath and, when a URL is known, publishes it
--- via baseNowPlaying:updateStationArtwork (errors are logged).
---
---@param waiting table Listener record with station, callback, generation.
---@param path string|nil Cached logo path, or nil on failure.
---@param url string|nil Public image URL for Now Playing.
function LogoCache:_notifyLogo(waiting, path, url)
	if path then
		waiting.station.logoPath = path
		local base = self.applet and self.applet.baseNowPlaying
		if url and base then
			local ok, err = pcall(
				base.updateStationArtwork,
				base,
				url,
				waiting.station,
				waiting.generation
			)
			if not ok then
				self.log:warn(
					"StandaloneRadio: logo publication failed: ",
					tostring(err)
				)
			end
		end
	end
	waiting.callback(path)
end

--- Makes sure a station's logo is cached, downloading it if needed.
---
--- Order: cache hit, user local logo, supplied favicon/remoteLogo, then a
--- TuneIn name search. Concurrent requests for one UUID share a download
--- (up to 16 listeners); failures are cached for an hour. Only stations
--- from known sources with a valid stationuuid are handled.
---
---@param station table|nil Station to fetch the logo for.
---@param callback fun(path: string|nil)|nil Called once with the cached
---  path, or nil when no logo is available.
function LogoCache:ensure(station, callback)
	callback = callback or function() end
	if
		not station
		or (
			station.source ~= "radiobrowser"
			and station.source ~= "radiofeeds"
			and station.source ~= "user"
			and station.source ~= "tunein"
			and station.source ~= "custom"
		)
	then
		callback(nil)
		return
	end
	local uuid = sanitize(station.stationuuid)
	if not uuid then
		callback(nil)
		return
	end
	local generation = self.applet
		and self.applet.streamPlayer
		and self.applet.streamPlayer.stationGeneration
	local waiting =
		{ station = station, callback = callback, generation = generation }
	local existing = self:_knownPath(uuid)
	local cachedUrl = existing
		and (
			self:_cachedUrl(uuid)
			or imageUrl(station.remoteLogo or station.favicon)
		)
	if existing and (cachedUrl or station.localLogoPath) then
		self.log:info("StandaloneRadio: logo cache hit ", uuid)
		self:_notifyLogo(waiting, existing, cachedUrl)
		return
	end
	local pending = self.pending[uuid]
	if pending then
		if #pending < MAX_LISTENERS then
			pending[#pending + 1] = waiting
		else
			self.log:warn("StandaloneRadio: logo listener limit ", uuid)
			callback(nil)
		end
		return
	end
	local failed = self.negative[uuid]
	local now = self.clock()
	if failed and now >= failed and now - failed < NEGATIVE_TTL then
		callback(nil)
		return
	end
	self.negative[uuid] = nil
	pending = { waiting }
	self.pending[uuid], self.active[uuid] = pending, true
	local finished, resolvedUrl = false, nil
	--- Completes the request once and notifies every waiting listener.
	---
	--- Remembers the source URL on success or records a negative-cache entry
	--- on failure.
	---
	---@param path string|nil Cached logo path, or nil on failure.
	local function finish(path)
		if finished then
			return
		end
		finished = true
		self.pending[uuid], self.active[uuid] = nil, nil
		if path then
			self.negative[uuid] = nil
			self:_rememberUrl(uuid, resolvedUrl)
		else
			self:_rememberFailure(uuid)
		end
		for _, waiting in ipairs(pending) do
			local ok, err =
				pcall(self._notifyLogo, self, waiting, path, resolvedUrl)
			if not ok then
				self.log:warn(
					"StandaloneRadio: logo callback failed: ",
					tostring(err)
				)
			end
		end
	end
	local tempPath = CACHE_DIR .. "/" .. uuid .. ".tmp"
	os.remove(tempPath)
	--- Tries the TuneIn name search and downloads its image, or finishes
	--- with nil.
	local function fallback()
		local ok, err = pcall(function()
			self:_lookupLogo(station, function(image)
				if finished then
					return
				end
				if not image then
					finish(nil)
					return
				end
				resolvedUrl = image
				self:_download(station, uuid, image, tempPath, finish)
			end)
		end)
		if not ok then
			self.log:warn(
				"StandaloneRadio: logo fallback failed: ",
				tostring(err)
			)
			finish(nil)
		end
	end
	--- Downloads the station's own favicon/remoteLogo, falling back to the
	--- name search when it is missing, invalid or fails.
	local function suppliedLogo()
		local favicon = trim(station.favicon or station.remoteLogo)
		if not imageUrl(favicon) then
			fallback()
			return
		end
		self.log:info(
			"StandaloneRadio: downloading logo ",
			uuid,
			" url=",
			UrlTransport.redact(favicon)
		)
		resolvedUrl = favicon
		self:_download(station, uuid, favicon, tempPath, function(path)
			if path then
				finish(path)
			else
				fallback()
			end
		end)
	end
	local ok, err = pcall(function()
		if station.source == "user" and station.localLogoPath then
			self:_cacheLocal(station, tempPath, function(path)
				if path then
					finish(path)
				else
					suppliedLogo()
				end
			end)
		else
			suppliedLogo()
		end
	end)
	if not ok then
		self.log:warn("StandaloneRadio: logo request failed: ", tostring(err))
		finish(nil)
	end
end
