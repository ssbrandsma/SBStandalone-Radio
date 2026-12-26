local tonumber, tostring, type = tonumber, tostring, type

local string = require("string")

module(...)

-- Split an HTTP(S) URL. A URL without a path (http://host:port, common in
-- Shoutcast playlists) requests "/"; the returned URL includes that "/".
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

local function stationName(station)
	if not station then
		return ""
	end
	return station.name or station.id or station.nameToken or ""
end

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

function displayName(station, applet)
	if station.name then
		return station.name
	end
	if station.nameToken and applet then
		return tostring(applet:string(station.nameToken))
	end
	return stationName(station)
end
