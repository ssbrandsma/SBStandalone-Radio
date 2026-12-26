local pcall, setmetatable, tostring, type = pcall, setmetatable, tostring, type

local string = require("string")

local Resolver = require("applets.StandaloneRadio.Resolver")
local UrlTransport = require("applets.StandaloneRadio.UrlTransport")
local StreamMetadata = require("applets.StandaloneRadio.StreamMetadata")

local okJson, json = pcall(require, "json")
if not okJson then
	json = nil
end

module(...)

local TrackArtwork = {}
TrackArtwork.__index = TrackArtwork
local API_HOST = "api.lms-community.org"
local MAX_RESPONSE_BYTES = 16 * 1024
local REQUEST_TIMEOUT_MS = 15000

--- Strips leading and trailing whitespace from a value's string form.
---
---@param value any Value to trim; nil becomes "".
---@return string trimmed Trimmed text.
---@return integer count Number of gsub substitutions (from gsub).
local function trim(value)
	return tostring(value or ""):gsub("^%s*(.-)%s*$", "%1")
end

--- Percent-encodes a string for use as one URL path segment.
---
--- Every byte except RFC 3986 unreserved characters becomes %XX.
---
---@param value string Raw segment text.
---@return string encoded Encoded segment.
local function encodePathSegment(value)
	return (
		string.gsub(value, "[^%w%-%._~]", function(character)
			return string.format("%%%02X", string.byte(character))
		end)
	)
end

--- Validates an artwork URL returned by the track artwork API.
---
---@param value any Picture field from the API response.
---@return string|nil url Trimmed URL when UrlTransport.artworkUrl accepts
---  it, otherwise nil.
local function httpPictureUrl(value)
	local url = trim(value)
	if not UrlTransport.artworkUrl(url) then
		return nil
	end
	return url
end

--- Creates a track artwork looker-up backed by api.lms-community.org.
---
---@param options table Fields: log (logger) and onArtworkUrl (optional
---  fun(station, streamTitle, pictureUrl, stationGeneration) for results).
---@return table artwork New TrackArtwork instance with its own Resolver.
function new(options)
	return setmetatable({
		log = options.log,
		resolver = Resolver.new({ log = options.log }),
		onArtworkUrl = options.onArtworkUrl,
		generation = 0,
	}, TrackArtwork)
end

--- Tells whether a lookup result still matches the latest request.
---
---@param generation integer Lookup generation captured at request time.
---@param key string Artist/title key of the request.
---@param station table Station the request was made for.
---@return boolean current True when generation, key and station id match.
function TrackArtwork:_isCurrent(generation, key, station)
	return self.generation == generation
		and self.currentKey == key
		and self.currentStationId == station.id
end

-- Only the latest title's lookup may hold a socket.
--- Cancels the in-flight lookup, if any, closing its socket.
function TrackArtwork:_cancel()
	local cancel = self.cancel
	self.cancel = nil
	if cancel then
		cancel()
	end
end

--- Cancels any lookup and forgets the current track for a station change.
---
--- Bumps the generation so late results are ignored.
---
---@param station table|nil New current station, or nil for none.
function TrackArtwork:reset(station)
	self:_cancel()
	self.generation = self.generation + 1
	self.currentKey = nil
	self.currentStationId = station and station.id or nil
end

--- Looks up cover art for the track named by an ICY StreamTitle.
---
--- Does nothing without JSON support, when the title has no artist, or
--- when the same track on the same station was already requested. Starts
--- an HTTP request (replacing any older one); on success with a valid
--- picture URL it calls onArtworkUrl. Stale results are dropped.
---
---@param station table|nil Current station (uses station.id).
---@param streamTitle string|nil Raw StreamTitle ("Artist - Title").
---@param stationGeneration any Opaque playback generation passed back to
---  onArtworkUrl so the caller can drop stale artwork.
function TrackArtwork:lookup(station, streamTitle, stationGeneration)
	if not station or not json then
		return
	end

	local title, artist = StreamMetadata.parse(streamTitle)
	if not artist then
		if self.currentKey ~= false then
			self:reset(station)
			self.currentKey = false
		end
		return
	end

	local key = artist .. "\0" .. title
	if key == self.currentKey and station.id == self.currentStationId then
		return
	end

	self:_cancel()
	self.generation = self.generation + 1
	local generation = self.generation
	self.currentKey = key
	self.currentStationId = station.id
	self.log:info(
		"StandaloneRadio: track artwork lookup artist=",
		artist,
		" title=",
		title
	)

	local path = "/music/track/"
		.. encodePathSegment(title)
		.. "/"
		.. encodePathSegment(artist)
		.. "/cover"
	local trace = UrlTransport.beginTrace
		and UrlTransport.beginTrace(
			"track-artwork:" .. tostring(station.id),
			"http://" .. API_HOST .. path
		)
	-- The stock Squeezebox HTTP client stalls on this Cloudflare endpoint
	-- when the connection is kept alive; fetch() always sends Connection: close.
	local ok, cancel = pcall(
		UrlTransport.fetch,
		"http://" .. API_HOST .. path,
		{
			log = self.log,
			resolver = self.resolver,
			maxBytes = MAX_RESPONSE_BYTES,
			timeoutMs = REQUEST_TIMEOUT_MS,
			accept = "application/json",
			direct = true,
			name = "StandaloneRadioTrackArtwork",
			userAgent = "StandaloneRadio/0.9.22",
			trace = trace,
		},
		function(body, err)
			if not self:_isCurrent(generation, key, station) then
				if trace then
					trace:finish("cancelled")
				end
				self.log:info("StandaloneRadio: ignoring stale artwork result")
				return
			end
			self.cancel = nil
			if err or not body then
				if trace then
					trace:finish(err)
				end
				self.log:warn(
					"StandaloneRadio: track artwork lookup failed ",
					tostring(err)
				)
				return
			end
			local ok, response = pcall(function()
				return json.decode(body)
			end)
			local picture = ok
				and type(response) == "table"
				and httpPictureUrl(response.picture)
			if not picture then
				self.log:info("StandaloneRadio: track artwork not found")
				return
			end

			self.log:info(
				"StandaloneRadio: track artwork API picture=",
				UrlTransport.redact(picture)
			)
			if self.onArtworkUrl then
				self.onArtworkUrl(
					station,
					streamTitle,
					picture,
					stationGeneration
				)
			end
		end
	)
	if not ok then
		if trace then
			trace:finish(cancel)
		end
		self.log:warn(
			"StandaloneRadio: track artwork request failed ",
			tostring(cancel)
		)
	elseif generation == self.generation then
		self.cancel = cancel
	end
end
