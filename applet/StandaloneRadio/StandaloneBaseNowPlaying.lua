local next = next
local pcall, setmetatable, tonumber, tostring, type =
	pcall, setmetatable, tonumber, tostring, type
local math = require("math")
local string = require("string")

local okHttp, RequestHttp = pcall(require, "jive.net.RequestHttp")
local okSocket, SocketHttp = pcall(require, "jive.net.SocketHttp")
local okTimer, Timer = pcall(require, "jive.ui.Timer")
local okLtn12, ltn12 = pcall(require, "ltn12")
local okJson, json = pcall(require, "json")
local StreamMetadata = require("applets.StandaloneRadio.StreamMetadata")
local UrlTransport = require("applets.StandaloneRadio.UrlTransport")
local jnt = jnt

module(...)

local Client = {}
Client.__index = Client

local HEARTBEAT_MS = 45000
local REQUEST_TIMEOUT_MS = 15000
local MAX_RESPONSE_BYTES = 16 * 1024
local RETRY_MS = { 2000, 5000, 10000, 30000 }

local STATE_MAP = {
	RESOLVING = "buffering",
	CONNECTING = "buffering",
	RECONNECTING = "buffering",
	CONNECTION_LOST = "buffering",
	PLAYING = "playing",
	PAUSED = "paused",
	FAILED = "error",
	STOPPED = "stopped",
}

--- Strips leading and trailing whitespace from a value's string form.
---
---@param value any Value to trim; nil becomes "".
---@return string trimmed Trimmed text.
---@return integer count Number of gsub substitutions (from gsub).
local function trim(value)
	return tostring(value or ""):gsub("^%s*(.-)%s*$", "%1")
end

-- CP1252 assignments for 0x80-0x9F; legacy ICY titles use them for quotes/dashes.
local CP1252 = {
	[128] = 8364,
	[130] = 8218,
	[131] = 402,
	[132] = 8222,
	[133] = 8230,
	[134] = 8224,
	[135] = 8225,
	[136] = 710,
	[137] = 8240,
	[138] = 352,
	[139] = 8249,
	[140] = 338,
	[142] = 381,
	[145] = 8216,
	[146] = 8217,
	[147] = 8220,
	[148] = 8221,
	[149] = 8226,
	[150] = 8211,
	[151] = 8212,
	[152] = 732,
	[153] = 8482,
	[154] = 353,
	[155] = 8250,
	[156] = 339,
	[158] = 382,
	[159] = 376,
}

--- Checks that a string is well-formed UTF-8.
---
--- Rejects overlong forms, surrogates, code points above U+10FFFF and
--- truncated or invalid continuation bytes.
---
---@param value string Bytes to validate.
---@return boolean valid True when the whole string is valid UTF-8.
local function validUtf8(value)
	local index = 1
	while index <= #value do
		local byte, count = string.byte(value, index), 0
		if byte >= 194 and byte <= 223 then
			count = 1
		elseif byte >= 224 and byte <= 239 then
			count = 2
		elseif byte >= 240 and byte <= 244 then
			count = 3
		elseif byte >= 128 then
			return false
		end
		local second = string.byte(value, index + 1)
		if
			second
			and (
				(byte == 224 and second < 160)
				or (byte == 237 and second >= 160)
				or (byte == 240 and second < 144)
				or (byte == 244 and second >= 144)
			)
		then
			return false
		end
		for offset = 1, count do
			local continuation = string.byte(value, index + offset)
			if not continuation or continuation < 128 or continuation > 191 then
				return false
			end
		end
		index = index + count + 1
	end
	return true
end

--- Encodes a code point between U+0080 and U+FFFF as UTF-8.
---
---@param code integer Code point (128-65535).
---@return string bytes Two- or three-byte UTF-8 sequence.
local function utf8Char(code)
	if code < 2048 then
		return string.char(192 + math.floor(code / 64), 128 + code % 64)
	end
	return string.char(
		224 + math.floor(code / 4096),
		128 + math.floor(code / 64) % 64,
		128 + code % 64
	)
end

-- Base rejects invalid UTF-8 and the JSON encoder emits raw control bytes, so
-- either would fail the whole update. Treat non-UTF-8 text as CP1252/Latin-1.
--- Makes text safe for Base: control bytes become spaces and non-UTF-8
--- text is transcoded from CP1252/Latin-1 to UTF-8.
---
---@param value any Text to clean; nil becomes "".
---@return string text Valid UTF-8 without control characters.
local function cleanText(value)
	value = string.gsub(tostring(value or ""), "[%z\1-\31]", " ")
	if validUtf8(value) then
		return value
	end
	return (
		string.gsub(value, "[\128-\255]", function(c)
			local byte = string.byte(c)
			return utf8Char(CP1252[byte] or byte)
		end)
	)
end

--- Cleans an optional metadata string and enforces a size limit.
---
---@param value any Candidate value; non-strings yield nil.
---@param maximum integer Exclusive byte limit of the Base field.
---@return string|nil text Cleaned text, or nil when empty or too long.
local function metadataText(value, maximum)
	if type(value) ~= "string" then
		return nil
	end
	value = cleanText(value)
	if value == "" or #value >= maximum then
		return nil
	end
	return value
end

--- Computes a deterministic djb2-style hash of a string.
---
---@param value string Text to hash.
---@return string hash Decimal hash modulo 2^31-1.
local function hashText(value)
	local hash = 5381
	for i = 1, #value do
		hash = (hash * 33 + string.byte(value, i)) % 2147483647
	end
	return tostring(hash)
end

-- Base's id buffers are 192 bytes; an oversized id would fail every update.
--- Cleans an id and replaces it with a hash when it would overflow Base's
--- 192-byte id buffer.
---
---@param id any Raw id.
---@return string id Id shorter than 192 bytes ("radio:id:<hash>" if not).
local function boundedId(id)
	id = cleanText(id)
	if #id < 192 then
		return id
	end
	return "radio:id:" .. hashText(id)
end

-- Match Base's existing 256-byte text fields without cutting UTF-8 codepoints.
--- Cleans text and truncates it to 255 bytes on a UTF-8 boundary.
---
---@param value any Text for a 256-byte Base field.
---@return string text Cleaned, possibly truncated text.
local function bounded(value)
	value = cleanText(value)
	local length = 255
	if #value <= length then
		return value
	end
	while length > 0 do
		local byte = string.byte(value, length + 1)
		if not byte or byte < 128 or byte >= 192 then
			break
		end
		length = length - 1
	end
	return value:sub(1, length)
end

--- Derives the stable, credential-free Now Playing id for a station.
---
--- Prefers "radio:<source>:<stationuuid>", then "radio:<id>" when the id
--- is meaningful, else a hash of the playlist/stream URL without userinfo.
---
---@param station table|nil Station record.
---@return string id Bounded station id.
local function safeStationId(station)
	local uuid = trim(station and station.stationuuid)
	if uuid ~= "" then
		return boundedId(
			"radio:" .. trim(station.source or "station") .. ":" .. uuid
		)
	end
	local id = trim(station and station.id)
	local name = trim(station and station.name)
	if
		id ~= ""
		and (
			id ~= name
			or station.source == "radiobrowser"
			or station.source == "radiofeeds"
		)
	then
		return boundedId("radio:" .. id)
	end
	-- Legacy/custom stations should normally already have an id from Stations,
	-- but use a bounded deterministic URL hash rather than credentials or name.
	local url = tostring(station and (station.playlistUrl or station.url) or "")
	url = string.gsub(url, "//[^/@]+@", "//")
	return "radio:url:" .. hashText(url)
end

--- Returns the station's display name (name, id or nameToken), bounded.
---
---@param station table|nil Station record.
---@return string name Cleaned name of at most 255 bytes.
local function stationName(station)
	return bounded(
		trim(station and (station.name or station.id or station.nameToken))
	)
end

--- Builds the claim capabilities table with every remote control disabled.
---
---@return table capabilities Map of capability name to false.
local function falseCapabilities()
	return {
		play = false,
		pause = false,
		stop = false,
		next = false,
		previous = false,
		seek = false,
		volume = false,
	}
end

--- Creates a client for Standalone Base's Now Playing HTTP API.
---
---@param options table|nil Fields: log, debug (verbose logging), host and
---  port (default 127.0.0.1:9000), request (optional fun(method, path,
---  payload, callback) replacing HTTP, for tests), timerFactory (optional
---  Timer constructor), isPlaybackOwner (fun(): boolean) and onPublished
---  (fun(stationGeneration), called after a generation's first update).
---@return table client New, idle Client.
function new(options)
	options = options or {}
	local client = setmetatable({
		log = options.log,
		debug = options.debug == true,
		host = options.host or "127.0.0.1",
		port = options.port or 9000,
		requestFn = options.request,
		timerFactory = options.timerFactory,
		isPlaybackOwner = options.isPlaybackOwner,
		onPublished = options.onPublished,
		retryIndex = 1,
		revision = 0,
		publishedRevision = -1,
		requestSerial = 0,
		stationGeneration = 0,
	}, Client)
	return client
end

--- Logs a message with the Now Playing API prefix if the level exists.
---
---@param level string Logger method name ("info", "warn", ...).
---@param ... any Message parts.
function Client:_log(level, ...)
	if self.log and self.log[level] then
		self.log[level](self.log, "StandaloneRadio NowPlayingAPI: ", ...)
	end
end

--- Logs at info level only when debug logging is enabled.
---
---@param ... any Message parts.
function Client:_debug(...)
	if self.debug then
		self:_log("info", ...)
	end
end

--- Creates a timer via the injected factory or Jive's Timer.
---
---@param delay number Interval in milliseconds.
---@param callback function Timer callback.
---@param once boolean|nil True for a one-shot timer.
---@return table|nil timer Unstarted timer, or nil when no Timer exists.
function Client:_timer(delay, callback, once)
	if self.timerFactory then
		return self.timerFactory(delay, callback, once)
	end
	if not okTimer then
		return nil
	end
	return Timer(delay, callback, once)
end

--- Stops and clears the timer stored in a named field.
---
---@param name string Field name ("retryTimer", "heartbeatTimer", ...).
function Client:_stopTimer(name)
	local timer = self[name]
	self[name] = nil
	if timer and timer.stop then
		timer:stop()
	end
end

--- Increments the snapshot revision so the next sync publishes an update.
function Client:_bump()
	self.revision = self.revision + 1
end

--- Builds the /api/nowplaying/update payload for the current station.
---
--- Combines station properties, declared and observed audio, ICY or timed
--- HLS metadata (episode data for podcasts) and artwork, all cleaned and
--- bounded for Base.
---
---@return table|nil snapshot Payload without session_id, or nil when no
---  station is active.
function Client:_snapshot()
	local station = self.station
	if not station then
		return nil
	end
	local title, artist = StreamMetadata.parse(self.metadata)
	if self.timedMetadata then
		title = self.timedMetadata.title
		artist = self.timedMetadata.artist
	end
	if station.episode then
		title = station.episodeTitle or station.name
		artist = station.podcast or ""
	end
	local artwork = metadataText(self.trackArtwork or self.stationArtwork, 384)
	local declaredCodec = station.codec
	if station.provider then
		declaredCodec = station.declaredCodec
	end
	local declaredAudio
	if metadataText(declaredCodec, 32) or tonumber(station.bitrate) then
		declaredAudio = {
			codec = metadataText(declaredCodec, 32),
			bitrate_kbps = tonumber(station.bitrate),
		}
	end
	local observed = station.observedAudio
	if observed and not next(observed) then
		observed = nil
	end
	return {
		state = self.desiredState or "buffering",
		live = not station.episode,
		position_ms = station.episode and (station.position_ms or 0) or 0,
		-- Directory values are declared station properties, not measured stream
		-- quality. Keep them separate from observed track.audio values.
		station = {
			id = safeStationId(station),
			name = stationName(station),
			description = metadataText(
				station.description or station.programDescription,
				256
			),
			homepage = metadataText(station.homepage, 384),
			country = metadataText(station.country or station.countrycode, 96),
			language = metadataText(station.language, 96),
			genre = metadataText(station.tags or station.genre, 256),
			logo = metadataText(self.stationArtwork, 384),
			stream_url = metadataText(UrlTransport.publicUrl(station.url), 384),
			audio = declaredAudio,
		},
		track = {
			id = safeStationId(station),
			station = stationName(station),
			title = bounded(title or station.catalogPlaying or ""),
			artist = bounded(artist or ""),
			album = bounded(
				station.episode and (station.podcast or "")
					or self.timedMetadata and self.timedMetadata.album
					or ""
			),
			duration_ms = station.episode and station.duration_ms or nil,
			content_type = station.episode
					and metadataText(station.enclosureType, 64)
				or nil,
			artwork_url = artwork,
			audio = observed, -- omit empty tables; the native API requires an object
		},
	}
end

-- RequestHttp historically considers only status 200 successful. Override its
-- response dispatch per request so the API's standards-compliant 201 claim
-- response remains available without patching SqueezePlay globally.
--- Sends a JSON request to the Now Playing API over SocketHttp.
---
--- Overrides t_setResponseBody so non-200 statuses such as 201 still reach
--- the callback. Bodies over 16 KiB are reported as errors. Stores the
--- socket in self.http so a timeout can close it.
---
---@param method string HTTP method ("GET" or "POST").
---@param path string Request path.
---@param payload table|nil JSON body for POST requests.
---@param callback fun(status: integer|nil, body: string|nil, err: string|nil)
---  Called once.
function Client:_nativeRequest(method, path, payload, callback)
	if not (okHttp and okSocket and okLtn12 and okJson) then
		callback(nil, nil, "HTTP/JSON support unavailable")
		return
	end
	local body = payload and json.encode(payload) or ""
	local completed = false
	local request
	--- Delivers the response to the callback only once.
	---
	---@param status integer|nil HTTP status.
	---@param response string|nil Response body.
	---@param err string|nil Error message.
	local function finish(status, response, err)
		if completed then
			return
		end
		completed = true
		callback(status, response, err)
	end
	request = RequestHttp(
		function(response, err)
			local status = request:t_getResponseStatus()
			if err then
				finish(status, nil, tostring(err))
				return
			end
			if response == nil then
				return
			end
			finish(status, response, nil)
		end,
		method,
		path,
		{
			t_bodySource = method == "POST" and ltn12.source.string(body)
				or nil,
			headers = {
				Host = self.host .. ":" .. tostring(self.port),
				["Content-Type"] = "application/json",
				["Content-Length"] = tostring(#body),
				Accept = "application/json",
				Connection = "close",
			},
		}
	)
	--- Completes the request for any status, enforcing the size limit.
	---
	---@param instance table The RequestHttp receiving the body.
	---@param response string|nil Complete response body.
	request.t_setResponseBody = function(instance, response)
		local status = instance:t_getResponseStatus()
		if type(response) == "string" and #response > MAX_RESPONSE_BYTES then
			finish(status, nil, "response too large")
		else
			finish(status, response or "", nil)
		end
	end
	local socket =
		SocketHttp(jnt, self.host, self.port, "StandaloneRadioNowPlayingAPI")
	--- Supplies the User-Agent header for Now Playing API requests.
	---
	---@return table headers Extra request headers.
	socket.t_getSendHeaders = function()
		return { ["User-Agent"] = "StandaloneRadio/0.9.22" }
	end
	self.http = socket
	local ok, err = pcall(function()
		socket:fetch(request)
	end)
	if not ok then
		finish(nil, nil, tostring(err))
	end
end

--- Sends a request through the injected request function or native HTTP.
---
---@param method string HTTP method.
---@param path string Request path.
---@param payload table|nil JSON body.
---@param callback fun(status: integer|nil, body: string|nil, err: string|nil)
---  Response callback.
function Client:_request(method, path, payload, callback)
	if self.requestFn then
		self.requestFn(method, path, payload, callback)
		return
	end
	self:_nativeRequest(method, path, payload, callback)
end

--- Schedules a sync after a failure with stepped backoff (2-30 s).
---
--- Does nothing when no activation or release is pending or a retry
--- timer is already set.
---
---@param reason string Failure description for the log.
function Client:_scheduleRetry(reason)
	if not self.activeIntent and not self.releaseRequested then
		return
	end
	if self.retryTimer then
		return
	end
	local delay = RETRY_MS[self.retryIndex] or RETRY_MS[#RETRY_MS]
	if self.retryIndex < #RETRY_MS then
		self.retryIndex = self.retryIndex + 1
	end
	self:_log("warn", tostring(reason), "; retry in ", tostring(delay), "ms")
	self.retryTimer = self:_timer(delay, function()
		self.retryTimer = nil
		self:_sync()
	end, true)
	if self.retryTimer then
		self.retryTimer:start()
	end
end

--- Starts the repeating 45 s heartbeat timer if not running.
---
--- Each tick sends a heartbeat while a session is active and idle.
function Client:_startHeartbeat()
	if self.heartbeatTimer then
		return
	end
	self.heartbeatTimer = self:_timer(HEARTBEAT_MS, function()
		if self.sessionId and self.activeIntent and not self.inFlight then
			self:_heartbeat()
		end
	end)
	if self.heartbeatTimer then
		self.heartbeatTimer:start()
	end
end

--- Forgets the session, resets published state and stops the heartbeat.
function Client:_invalidateSession()
	self.sessionId, self.sessionGeneration = nil, nil
	self.publishedStationGeneration = nil
	self.publishedRevision = -1
	self:_stopTimer("heartbeatTimer")
end

--- Sends one API request with a 15 s timeout, decoding JSON responses.
---
--- Only one request is in flight at a time. A timeout closes the socket
--- and schedules a retry; late responses of superseded requests are
--- dropped. Undecodable bodies set err to "invalid JSON response".
---
---@param kind string Request kind for logs ("claim", "update", ...).
---@param method string HTTP method.
---@param path string Request path.
---@param payload table|nil JSON body.
---@param handler fun(status: integer|nil, response: table|nil, err: any)
---  Called with the decoded response.
---@return boolean sent False when another request is in flight.
function Client:_send(kind, method, path, payload, handler)
	if self.inFlight then
		return false
	end
	self.requestSerial = self.requestSerial + 1
	local serial = self.requestSerial
	self.inFlight = { serial = serial, kind = kind }
	self:_debug(
		"request seq=",
		tostring(serial),
		" kind=",
		kind,
		" stationGeneration=",
		tostring(self.stationGeneration),
		" sessionGeneration=",
		tostring(self.sessionGeneration or "none")
	)
	self:_stopTimer("requestTimer")
	self.requestTimer = self:_timer(REQUEST_TIMEOUT_MS, function()
		if not self.inFlight or self.inFlight.serial ~= serial then
			return
		end
		self.inFlight = nil
		if self.http and self.http.close then
			pcall(function()
				self.http:close("timeout")
			end)
		end
		self:_scheduleRetry(kind .. " timeout")
	end, true)
	if self.requestTimer then
		self.requestTimer:start()
	end
	self:_request(method, path, payload, function(status, body, err)
		if not self.inFlight or self.inFlight.serial ~= serial then
			return
		end
		self.inFlight = nil
		self:_stopTimer("requestTimer")
		self:_debug(
			"response seq=",
			tostring(serial),
			" kind=",
			kind,
			" status=",
			tostring(status or err or "unavailable"),
			" stationGeneration=",
			tostring(self.stationGeneration)
		)
		local decoded
		if body and body ~= "" and okJson then
			local ok, value = pcall(function()
				return json.decode(body)
			end)
			if ok and type(value) == "table" then
				decoded = value
			else
				err = err or "invalid JSON response"
			end
		end
		handler(status, decoded, err)
	end)
	return true
end

--- Claims the Now Playing session for the radio source.
---
--- On a 201 with a session id and generation, stores the session, starts
--- the heartbeat and syncs; otherwise schedules a retry.
function Client:_claim()
	if not self.activeIntent or self.sessionId then
		return
	end
	self:_log("info", "claim requested station=", stationName(self.station))
	self:_send("claim", "POST", "/api/nowplaying/claim", {
		source = "radio",
		name = "Standalone Radio",
		capabilities = falseCapabilities(),
	}, function(status, response, err)
		if
			status == 201
			and response
			and response.success == true
			and response.active == true
			and type(response.session_id) == "string"
			and response.session_id ~= ""
			and tonumber(response.generation)
		then
			self.sessionId = response.session_id
			self.sessionGeneration = tonumber(response.generation)
			self.retryIndex = 1
			self:_log(
				"info",
				"session acquired generation=",
				tostring(self.sessionGeneration)
			)
			self:_startHeartbeat()
			self:_sync()
		else
			self:_scheduleRetry(
				"claim failed HTTP " .. tostring(status or err or "unavailable")
			)
		end
	end)
end

--- Checks whether another source took over Now Playing after a lost
--- session.
---
--- If another source is active the radio gives up its claim; otherwise it
--- syncs (and so reclaims). Failures schedule a retry.
function Client:_probeOwnership()
	self:_send(
		"status",
		"GET",
		"/api/nowplaying",
		nil,
		function(status, response, err)
			if status == 200 and response and response.api_version == 1 then
				if response.active == true then
					-- A real owner replaced us. Wait for a new explicit radio activation;
					-- repeatedly reclaiming here would create an ownership fight.
					self.activeIntent = false
					self.releaseRequested = false
					self:_log(
						"warn",
						"session replaced by another active source"
					)
				else
					self:_sync()
				end
			else
				self:_scheduleRetry(
					"status probe failed HTTP "
						.. tostring(status or err or "unavailable")
				)
			end
		end
	)
end

--- Handles a 409 from Base: drops the session and probes ownership when
--- the radio still owns playback, otherwise abandons the claim.
function Client:_sessionLost()
	self:_log("warn", "session lost")
	self:_invalidateSession()
	if
		self.activeIntent
		and (not self.isPlaybackOwner or self.isPlaybackOwner())
	then
		self:_probeOwnership()
	else
		self.activeIntent = false
		self.releaseRequested = false
	end
end

--- Publishes the current snapshot for the active session.
---
--- On success records the revision and calls onPublished once per station
--- generation. A 409 means the session was lost; other 4xx (except 408 and
--- 429) mark the revision as handled; other failures retry.
function Client:_update()
	local snapshot = self:_snapshot()
	if not snapshot or not self.sessionId then
		return
	end
	local revision, token = self.revision, self.sessionId
	local stationGeneration = self.stationGeneration
	snapshot.session_id = token
	self:_send(
		"update",
		"POST",
		"/api/nowplaying/update",
		snapshot,
		function(status, response, err)
			if token ~= self.sessionId then
				self:_sync()
				return
			end
			if status == 200 and response and response.success == true then
				self.retryIndex = 1
				if revision > self.publishedRevision then
					self.publishedRevision = revision
				end
				self:_debug(
					"published station=",
					safeStationId(self.station),
					" stationGeneration=",
					tostring(stationGeneration),
					" revision=",
					tostring(revision),
					" state=",
					tostring(snapshot.state),
					" metadata=",
					snapshot.track.title and "present" or "empty"
				)
				if
					stationGeneration == self.stationGeneration
					and self.publishedStationGeneration ~= stationGeneration
				then
					self.publishedStationGeneration = stationGeneration
					if self.onPublished then
						local ok, callbackErr =
							pcall(self.onPublished, stationGeneration)
						if not ok then
							self:_log(
								"warn",
								"onPublished failed: ",
								tostring(callbackErr)
							)
						end
					end
				end
				self:_sync()
			elseif status == 409 then
				self:_sessionLost()
			elseif
				type(status) == "number"
				and status >= 400
				and status < 500
				and status ~= 408
				and status ~= 429
			then
				-- Base rejected this snapshot's content; resending it unchanged cannot
				-- succeed. The next metadata/state change publishes a new revision.
				self:_log(
					"warn",
					"update rejected HTTP ",
					tostring(status),
					" reason=",
					tostring(response and response.error or err or "unknown")
				)
				self.retryIndex = 1
				if revision > self.publishedRevision then
					self.publishedRevision = revision
				end
				self:_sync()
			else
				self:_scheduleRetry(
					"update failed HTTP "
						.. tostring(status or err or "unavailable")
						.. " reason="
						.. tostring(
							response and response.error or err or "unknown"
						)
				)
			end
		end
	)
end

--- Sends a heartbeat to keep the session alive, then syncs.
---
--- A 409 is treated as a lost session; other failures retry.
function Client:_heartbeat()
	local token = self.sessionId
	self:_send(
		"heartbeat",
		"POST",
		"/api/nowplaying/heartbeat",
		{ session_id = token },
		function(status, response, err)
			-- Changes made while this request was in flight are still unsent.
			if token ~= self.sessionId then
				self:_sync()
				return
			end
			if status == 200 and response and response.success == true then
				self.retryIndex = 1
				self:_sync()
			elseif status == 409 then
				self:_sessionLost()
			else
				self:_scheduleRetry(
					"heartbeat failed HTTP "
						.. tostring(status or err or "unavailable")
				)
			end
		end
	)
end

--- Releases the Now Playing session, if one is held.
---
--- Success or 409 clears the session; other failures retry.
function Client:_release()
	local token = self.sessionId
	if not token then
		self.releaseRequested = false
		return
	end
	self:_send(
		"release",
		"POST",
		"/api/nowplaying/release",
		{ session_id = token },
		function(status, response, err)
			if token ~= self.sessionId then
				self:_sync()
				return
			end
			if status == 200 and response and response.success == true then
				self:_log("info", "released")
				self.releaseRequested = false
				self:_invalidateSession()
				self:_sync()
			elseif status == 409 then
				self.releaseRequested = false
				self:_invalidateSession()
				self:_sync()
			else
				self:_scheduleRetry(
					"release failed HTTP "
						.. tostring(status or err or "unavailable")
				)
			end
		end
	)
end

--- Performs the next pending API step: claim, update or release.
---
--- Does nothing while a request is in flight; cancels a pending retry.
function Client:_sync()
	if self.inFlight then
		return
	end
	self:_stopTimer("retryTimer")
	if not self.sessionId then
		if self.activeIntent then
			self:_claim()
		else
			self.releaseRequested = false
		end
	elseif self.publishedRevision < self.revision then
		self:_update()
	elseif self.releaseRequested then
		self:_release()
	end
end

--- Activates a station and claims or updates Now Playing.
---
--- Ignores activations older than the current generation. Resets the
--- track artwork, keeps metadata only for the same station and sets the
--- state to buffering.
---
---@param station table|nil Station being played.
---@param stationGeneration integer|nil Playback generation (defaults to
---  the next generation).
function Client:activate(station, stationGeneration)
	if not station then
		return
	end
	stationGeneration = tonumber(stationGeneration)
		or (self.stationGeneration + 1)
	if stationGeneration < self.stationGeneration then
		self:_debug(
			"ignored stale activation stationGeneration=",
			tostring(stationGeneration)
		)
		return
	end
	local changed = not self.station
		or safeStationId(self.station) ~= safeStationId(station)
	self.station = station
	self.stationGeneration = stationGeneration
	self.stationArtwork = UrlTransport.artworkUrl(
		station.remoteLogo or station.favicon,
		self.debug and self.log or nil
	)
	self.trackArtwork = nil
	self.metadataGeneration = (self.metadataGeneration or 0) + 1
	self.activeIntent = true
	self.releaseRequested = false
	if changed then
		self.metadata = nil
		self.timedMetadata = nil
	end
	self.desiredState = "buffering"
	self:_bump()
	self:_debug(
		"station activated id=",
		safeStationId(station),
		" stationGeneration=",
		tostring(self.stationGeneration)
	)
	self:_sync()
end

--- Replaces the current station record when its identity changed.
---
--- Clears ICY metadata on change. Stale generations are ignored.
---
---@param station table|nil Updated station record.
---@param stationGeneration integer|nil Generation the update belongs to.
function Client:updateStation(station, stationGeneration)
	if not station then
		return
	end
	stationGeneration = tonumber(stationGeneration) or self.stationGeneration
	if stationGeneration ~= self.stationGeneration then
		self:_debug(
			"ignored stale station callback stationGeneration=",
			tostring(stationGeneration)
		)
		return
	end
	if
		not self.station
		or safeStationId(self.station) ~= safeStationId(station)
	then
		self.station, self.metadata = station, nil
		self:_bump()
		self:_sync()
	end
end

--- Maps a StreamPlayer state to a Now Playing state and publishes it.
---
--- Refreshes the station record (bumping on observed audio changes).
--- "stopped", or "error" for an episode, ends the claim and requests a
--- release. Stale generations are ignored.
---
---@param state string StreamPlayer state (e.g. "PLAYING") or API state.
---@param station table|nil Station the state refers to.
---@param stationGeneration integer|nil Generation the state belongs to.
function Client:updateState(state, station, stationGeneration)
	stationGeneration = tonumber(stationGeneration) or self.stationGeneration
	if stationGeneration ~= self.stationGeneration then
		self:_debug(
			"ignored stale state=",
			tostring(state),
			" stationGeneration=",
			tostring(stationGeneration)
		)
		return
	end
	local mapped = STATE_MAP[state] or state
	if not mapped then
		return
	end
	if
		station
		and self.station
		and safeStationId(station) == safeStationId(self.station)
	then
		local oldAudio, newAudio =
			self.station.observedAudio or {}, station.observedAudio or {}
		if
			oldAudio.codec ~= newAudio.codec
			or oldAudio.bitrate_kbps ~= newAudio.bitrate_kbps
		then
			self:_bump()
		end
		self.station = station
	end
	self:_debug(
		"state=",
		tostring(state),
		" mapped=",
		tostring(mapped),
		" station=",
		station and safeStationId(station) or "none",
		" stationGeneration=",
		tostring(self.stationGeneration)
	)
	if
		mapped == "stopped"
		or mapped == "error" and self.station and self.station.episode
	then
		self.activeIntent = false
		self.releaseRequested = true
	end
	if self.desiredState ~= mapped then
		self.desiredState = mapped
		self:_bump()
	end
	self:_sync()
end

--- Publishes the playback position of the current podcast episode.
---
--- Ignored for live stations, other stations, stale generations and
--- invalid positions.
---
---@param position number Position in milliseconds.
---@param station table|nil Station the position refers to.
---@param stationGeneration integer Generation the position belongs to.
function Client:updatePosition(position, station, stationGeneration)
	if
		stationGeneration ~= self.stationGeneration
		or not self.station
		or not self.station.episode
		or not station
		or safeStationId(station) ~= safeStationId(self.station)
		or type(position) ~= "number"
		or position < 0
	then
		return
	end
	self.station.position_ms = position
	self:_bump()
	self:_sync()
end

--- Publishes a new ICY StreamTitle for the current station.
---
--- Clears timed metadata and track artwork when the title changes. Stale
--- generations and other stations are ignored.
---
---@param streamTitle string|nil Raw StreamTitle; blank clears metadata.
---@param station table|nil Station the metadata refers to.
---@param stationGeneration integer|nil Generation the metadata belongs to.
function Client:updateMetadata(streamTitle, station, stationGeneration)
	stationGeneration = tonumber(stationGeneration) or self.stationGeneration
	if
		stationGeneration ~= self.stationGeneration
		or (
			station
			and self.station
			and safeStationId(station) ~= safeStationId(self.station)
		)
	then
		self:_debug(
			"ignored stale metadata stationGeneration=",
			tostring(stationGeneration)
		)
		return
	end
	local value = trim(streamTitle)
	if value == "" then
		value = nil
	end
	if value == self.metadata then
		return
	end
	self.metadata = value
	self.timedMetadata = nil
	self.trackArtwork = nil
	self.metadataGeneration = (self.metadataGeneration or 0) + 1
	self:_bump()
	self:_debug(
		"metadata changed station=",
		self.station and safeStationId(self.station) or "none",
		" stationGeneration=",
		tostring(self.stationGeneration),
		" value=",
		value and "present" or "empty"
	)
	self:_sync()
end

-- Structured HLS updates bypass ICY's display-string splitting and external
-- artwork lookup. Timestamp-only tags never reach this path.
--- Applies a structured HLS metadata event (title, artist, album, artwork).
---
--- Missing fields keep their previous values; a track change clears the
--- track artwork and an unspecified album.
---
---@param event table HLS event with optional title, artist, album and
---  artwork_url.
---@param station table Station the event belongs to.
---@param stationGeneration integer Generation the event belongs to.
---@return boolean accepted False when the event is stale or for another
---  station.
function Client:updateTimedMetadata(event, station, stationGeneration)
	if
		stationGeneration ~= self.stationGeneration
		or not station
		or not self.station
		or safeStationId(station) ~= safeStationId(self.station)
	then
		return false
	end
	local prior = self.timedMetadata or {}
	local title = type(event.title) == "string"
			and event.title ~= ""
			and event.title
		or prior.title
	local artist = type(event.artist) == "string"
			and event.artist ~= ""
			and event.artist
		or prior.artist
	local album = type(event.album) == "string"
			and event.album ~= ""
			and event.album
		or prior.album
	local changed = title ~= prior.title
		or artist ~= prior.artist
		or (
			type(event.album) == "string"
			and event.album ~= ""
			and album ~= prior.album
		)
	if changed then
		self.trackArtwork = nil
		if not event.album or event.album == "" then
			album = nil
		end
	end
	local artwork = type(event.artwork_url) == "string"
			and UrlTransport.artworkUrl(event.artwork_url)
		or nil
	local different = changed
		or album ~= prior.album
		or (artwork and artwork ~= self.trackArtwork)
	if not different then
		return true
	end
	self.timedMetadata = { title = title, artist = artist, album = album }
	if artwork then
		self.trackArtwork = artwork
	end
	self.metadataGeneration = (self.metadataGeneration or 0) + 1
	self:_bump()
	self:_sync()
	return true
end

--- Sets the station logo URL published to Now Playing.
---
---@param url string|nil Logo URL, validated with UrlTransport.artworkUrl.
---@param station table|nil Station the logo belongs to.
---@param stationGeneration integer|nil Generation the logo belongs to.
---@return boolean set True when a valid logo URL is now published; false
---  when stale or the URL is invalid (which clears the logo).
function Client:updateStationArtwork(url, station, stationGeneration)
	stationGeneration = tonumber(stationGeneration) or self.stationGeneration
	if
		stationGeneration ~= self.stationGeneration
		or (
			station
			and self.station
			and safeStationId(station) ~= safeStationId(self.station)
		)
	then
		self:_debug(
			"ignored stale station artwork stationGeneration=",
			tostring(stationGeneration)
		)
		return false
	end
	local value = UrlTransport.artworkUrl(url, self.debug and self.log or nil)
	if value == self.stationArtwork then
		return value ~= nil
	end
	self.stationArtwork = value
	self:_bump()
	self:_sync()
	return value ~= nil
end

--- Sets the cover art for the current ICY track.
---
--- Ignored when stale, for another station or when the StreamTitle no
--- longer matches the current metadata.
---
---@param url string Artwork URL, validated with UrlTransport.artworkUrl.
---@param station table|nil Station the artwork belongs to.
---@param stationGeneration integer|nil Generation the artwork belongs to.
---@param streamTitle string|nil StreamTitle the artwork was looked up for.
---@return boolean accepted True when the artwork is (now) published.
function Client:updateTrackArtwork(url, station, stationGeneration, streamTitle)
	stationGeneration = tonumber(stationGeneration) or self.stationGeneration
	local metadata = trim(streamTitle)
	if metadata == "" then
		metadata = nil
	end
	if
		stationGeneration ~= self.stationGeneration
		or metadata ~= self.metadata
		or (
			station
			and self.station
			and safeStationId(station) ~= safeStationId(self.station)
		)
	then
		self:_debug(
			"ignored stale track artwork stationGeneration=",
			tostring(stationGeneration)
		)
		return false
	end
	local value = UrlTransport.artworkUrl(url, self.debug and self.log or nil)
	if not value then
		return false
	end
	if value == self.trackArtwork then
		return true
	end
	self.trackArtwork = value
	self:_bump()
	self:_debug(
		"track artwork changed stationGeneration=",
		tostring(self.stationGeneration)
	)
	self:_sync()
	return true
end

--- Ends the radio's claim: publishes "stopped" and releases the session.
function Client:release()
	self.activeIntent = false
	self.releaseRequested = true
	if self.desiredState ~= "stopped" then
		self.desiredState = "stopped"
		self:_bump()
	end
	self:_sync()
end

--- Releases the session and stops the retry and heartbeat timers.
function Client:shutdown()
	self:release()
	self:_stopTimer("retryTimer")
	self:_stopTimer("heartbeatTimer")
end

-- Test/support exports; no session token is exposed.
--- Returns a token-free summary of the client's state for tests/support.
---
---@return table status activeIntent, hasSession, generation (session),
---  stationGeneration, state and revision.
function Client:status()
	return {
		activeIntent = self.activeIntent == true,
		hasSession = self.sessionId ~= nil,
		generation = self.sessionGeneration,
		stationGeneration = self.stationGeneration,
		state = self.desiredState,
		revision = self.revision,
	}
end

--- Maps a StreamPlayer state name to its Now Playing API state.
---
---@param state string StreamPlayer state (e.g. "CONNECTING").
---@return string|nil state API state, or nil for unknown states.
function mapState(state)
	return STATE_MAP[state]
end
--- Exposes the Now Playing station id derivation (for tests).
---
---@param station table|nil Station record.
---@return string id Bounded station id.
function stationId(station)
	return safeStationId(station)
end
