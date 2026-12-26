local tonumber, tostring, type = tonumber, tostring, type

local string = require("string")

module(...)

-- Split an HTTP(S) URL. A URL without a path (http://host:port, common in
-- Shoutcast playlists) requests "/"; the returned URL includes that "/".
--- Splits an HTTP(S) URL into its parts.
---
--- A URL without a path (http://host:port, common in Shoutcast playlists)
--- requests "/"; the returned URL includes that "/".
---
---@param url any URL to split; non-strings yield nil.
---@return string|nil url Normalised URL with a path, or nil when invalid.
---@return string|nil scheme "http" or "https".
---@return string|nil host Host name.
---@return string|nil port Port digits, or "" when absent.
---@return string|nil path Request path starting with "/".
function splitUrl(url)
	if type(url) ~= "string" then
		return nil
	end
	local scheme, host, port, rest =
		string.match(url, "^(https?)://([^/:?#%s]+):?(%d*)(.*)$")
	if not host or (rest ~= "" and not string.match(rest, "^[/?#]")) then
		return nil
	end
	local path = string.sub(rest, 1, 1) == "/" and rest or "/" .. rest
	return string.sub(url, 1, #url - #rest) .. path, scheme, host, port, path
end

--- Validates station.url and fills host, port, path and scheme fields.
---
--- Rejects control characters (the path is written into the request line)
--- and encodes literal spaces as %20 in url and path. Modifies station.
---
---@param station table Station with a url field.
---@return boolean|nil ok True on success, nil on failure.
---@return string|nil err Reason the URL was rejected.
local function parseUrl(station)
	if type(station.url) ~= "string" then
		return nil, "URL required"
	end
	-- The path is written verbatim into the HTTP request line: never allow
	-- CR/LF or other control characters from any station source.
	if string.find(station.url, "%c") then
		return nil, "URL contains control characters"
	end
	local url, scheme, host, port, path = splitUrl(station.url)
	if not url then
		return nil, "URL must be an HTTP or HTTPS URL with a path"
	end

	-- Literal spaces are invalid in a request target; send them as %20.
	station.url = string.gsub(url, " ", "%%20")
	station.host = host
	station.port = (port == "" and (scheme == "https" and 443 or 80))
		or tonumber(port)
	station.path = string.gsub(path, " ", "%%20")
	station.scheme = scheme
	return true
end

--- Returns the best available plain name for a station.
---
---@param station table|nil Station table.
---@return string name name, id, nameToken or "" in that order.
local function stationName(station)
	if not station then
		return ""
	end
	return station.name or station.id or station.nameToken or ""
end

--- Validates and normalises a station table in place.
---
--- Parses the URL (see parseUrl), defaults id to stationuuid or the name,
--- and converts id and name to strings.
---
---@param station any Station candidate.
---@return table|nil station The same table on success, nil on failure.
---@return string|nil err Error message when validation fails.
function normalize(station)
	if type(station) ~= "table" then
		return nil, "station required"
	end

	local parsed, err = parseUrl(station)
	if not parsed then
		return nil, err
	end

	if not station.id or station.id == "" then
		station.id = station.stationuuid or stationName(station)
	end
	if station.id then
		station.id = tostring(station.id)
	end
	if station.name then
		station.name = tostring(station.name)
	end
	return station
end

--- Returns the name to show for a station.
---
--- Uses station.name, else the localised string for station.nameToken when
--- an applet is given, else the fallback from stationName.
---
---@param station table Station table.
---@param applet table|nil Applet used to localise nameToken.
---@return string name Display name.
function displayName(station, applet)
	if station.name then
		return station.name
	end
	if station.nameToken and applet then
		return tostring(applet:string(station.nameToken))
	end
	return stationName(station)
end
