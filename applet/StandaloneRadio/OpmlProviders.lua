local M = {}
--- Derives a stable RadioFeeds station key from a stream URL.
---
--- Uses a djb2-style hash reduced modulo 2^31-1 and prefixes it with "rf".
---
---@param url string Station stream URL.
---@return string key Key such as "rf123456".
local function stationKey(url)
	local hash = 5381
	for index = 1, #url do
		hash = (hash * 33 + string.byte(url, index)) % 2147483647
	end
	return "rf" .. tostring(hash)
end

--- Determines the codec of a RadioFeeds OPML item.
---
--- Prefers an explicit item.codec; otherwise inspects title markers such as
--- "(aac+)", "(ogg)" or "(flac)" and falls back to "mp3".
---
---@param item table Parsed OPML item with optional codec and title fields.
---@return string codec Lower-case codec name.
local function stationCodec(item)
	local explicit = string.lower(tostring(item.codec or ""))
	if explicit ~= "" then
		return explicit
	end
	local title = string.lower(tostring(item.title or ""))
	if
		string.find(title, "(aacplus)", 1, true)
		or string.find(title, "(aac+)", 1, true)
	then
		return "aac+"
	end
	if string.find(title, "%(aac[%s%)]") then
		return "aac"
	end
	if string.find(title, "(ogg)", 1, true) then
		return "ogg"
	end
	if string.find(title, "(flac)", 1, true) then
		return "flac"
	end
	if
		string.find(title, "(aiff)", 1, true)
		or string.find(title, "(aif)", 1, true)
	then
		return "aif"
	end
	if string.find(title, "(pcm)", 1, true) then
		return "pcm"
	end
	return "mp3"
end

--- Percent-encodes every character outside the RFC 3986 unreserved set.
---
---@param value any Value to encode; converted with tostring.
---@return string encoded URL-safe string.
local function encode(value)
	return (
		tostring(value):gsub("([^A-Za-z0-9%-_%.~])", function(c)
			return string.format("%%%02X", c:byte())
		end)
	)
end
--- Returns the configuration table for an OPML directory provider.
---
--- Known ids are "radiofeeds", "custom" and "tunein"; any other id raises an
--- assertion error. For TuneIn, a non-empty options.partnerId is appended to
--- opml.radiotime.com URLs that do not already carry one.
---
---@param id string Provider id.
---@param options table|nil Optional settings; only partnerId is used.
---@return table provider Provider descriptor (id, name, root, search, hooks).
function M.get(id, options)
	if id == "radiofeeds" then
		return {
			id = id,
			name = "RadioFeeds",
			--- Returns the RadioFeeds station key for an OPML item.
			---
			---@param item table OPML item with a url field.
			---@return string key Hash-based key prefixed with "rf".
			stationKey = function(item)
				return stationKey(item.url)
			end,
			--- Adds RadioFeeds id, stationuuid and codec fields to a station.
			---
			---@param station table Station being built; modified in place.
			---@param item table Source OPML item (url, codec, title).
			decorateStation = function(station, item)
				local key = stationKey(item.url)
				station.id = "radiofeeds:" .. key
				station.stationuuid = key
				station.codec = stationCodec(item)
				station.declaredCodec = station.codec
			end,
			root = "http://www.radiofeeds.co.uk/MyPicks/menu.opml?username=forusewithstandalone",
			search = "http://www.radiofeeds.co.uk/MyPicks/integsearchall.opml?term={QUERY}&username=forusewithstandalone&search=1&center=1",
		}
	end
	if id == "custom" then
		return {
			id = id,
			name = "Custom OPML",
			directoryCacheTtl = 60,
			--- Returns a djb2-style hash of a custom OPML item's URL.
			---
			---@param item table OPML item with a url field.
			---@return string key Decimal hash string.
			stationKey = function(item)
				local hash = 5381
				for i = 1, #item.url do
					hash = (hash * 33 + item.url:byte(i)) % 2147483647
				end
				return tostring(hash)
			end,
		}
	end
	assert(id == "tunein", "unknown OPML provider")
	-- No borrowed partner IDs, user location, account credentials or bypasses.
	local partner = options and options.partnerId
	--- Appends the configured TuneIn partnerId to an opml.radiotime.com URL.
	---
	--- Other URLs, and URLs that already contain partnerid=, are returned
	--- unchanged. The scheme is never upgraded to HTTPS.
	---
	---@param url string Directory or stream URL.
	---@return string url Possibly extended URL.
	local function prepare(url)
		if not url:match("^https?://opml%.radiotime%.com/") then
			return url
		end
		-- Preserve provider links: forcing HTTPS fails with the radio TLS stack.
		if
			partner
			and partner ~= ""
			and not url:lower():find("partnerid=", 1, true)
		then
			url = url
				.. (url:find("?", 1, true) and "&" or "?")
				.. "partnerId="
				.. encode(partner)
		end
		return url
	end
	return {
		id = id,
		name = "TuneIn",
		requiresResolution = true,
		root = prepare("http://opml.radiotime.com/Browse.ashx"),
		search = prepare("http://opml.radiotime.com/Search.ashx?query={QUERY}"),
		prepareUrl = prepare,
		--- Tells whether a URL is a TuneIn Tune.ashx link needing resolution.
		---
		---@param url string Item URL.
		---@return boolean resolver True for opml.radiotime.com Tune.ashx URLs.
		isResolver = function(url)
			return url:lower()
				:match("^https?://opml%.radiotime%.com/tune%.ashx[?]") ~= nil
		end,
	}
end
return M
