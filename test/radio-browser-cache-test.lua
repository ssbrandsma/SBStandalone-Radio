-- RadioBrowser refresh against an in-memory filesystem and HTTP double.
local files, failWrite, failOpen, responses = {}, nil, nil, {}
local realIo, realOs = io, os
local function reader(content)
	local position = 1
	return {
		read = function(_, mode)
			if mode == "*a" then
				local rest = content:sub(position)
				position = #content + 1
				return rest
			end
			if position > #content then
				return nil
			end
			local line, nextPosition = content:match("([^\n]*)\n?()", position)
			position = nextPosition
			return line
		end,
		lines = function(self)
			return function()
				return self:read("*l")
			end
		end,
		close = function()
			return true
		end,
	}
end
local fakeIo = {
	open = function(path, mode)
		if failOpen and path:find(failOpen, 1, true) then
			return nil
		end
		if mode:sub(1, 1) == "r" then
			return files[path] and reader(files[path])
		end
		files[path] = ""
		local writer = {}
		function writer:write(...)
			if failWrite and failWrite(path) then
				return nil, "No space left on device"
			end
			files[path] = files[path] .. table.concat({ ... })
			return self
		end
		function writer:close()
			return true
		end
		return writer
	end,
}
local fakeOs = {
	time = realOs.time,
	remove = function(path)
		files[path] = nil
		return true
	end,
	rename = function(from, to)
		if not files[from] then
			return nil
		end
		files[to] = files[from]
		files[from] = nil
		return true
	end,
}
local function encode(value)
	if type(value) == "string" then
		return string.format("%q", value)
	end
	if type(value) ~= "table" then
		return tostring(value)
	end
	local parts = {}
	for key, item in pairs(value) do
		parts[#parts + 1] = "[" .. encode(key) .. "]=" .. encode(item)
	end
	return "{" .. table.concat(parts, ",") .. "}"
end
package.preload.json = function()
	return {
		encode = encode,
		decode = function(text)
			return assert(loadstring("return " .. text))()
		end,
	}
end
package.preload.lfs = function()
	return {
		mkdir = function() end,
		attributes = function(path)
			return files[path] and "file" or nil
		end,
	}
end
package.preload["jive.ui.Timer"] = function()
	return function()
		return { start = function() end, stop = function() end }
	end
end
package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path)
		return { sink = sink, path = path }
	end
end
package.preload["jive.net.SocketHttp"] = function()
	return function()
		return {
			fetch = function(_, request)
				request.sink(nil)
				request.sink(
					(
						assert(
							table.remove(responses, 1),
							"unexpected request " .. request.path
						)
					)
				)
			end,
		}
	end
end
package.preload["applets.StandaloneRadio.Resolver"] = function()
	return {
		new = function()
			return {
				resolve = function(_, host, callback)
					callback("203.0.113.1")
				end,
			}
		end,
	}
end
io, os = fakeIo, fakeOs
local RadioBrowser = require("applets.StandaloneRadio.RadioBrowser")
io, os = realIo, realOs

local log = { info = function() end, warn = function() end }
local browser = RadioBrowser.new({ log = log })
local function item(id, url)
	return {
		name = "Station " .. id,
		stationuuid = id,
		codec = "MP3",
		url = url or "http://example.org/" .. id,
		lastcheckok = 1,
	}
end
local function refresh(body)
	responses = { body }
	local result, err
	browser:refresh("NL", function(directory, failure)
		result, err = directory, failure
	end)
	return result, err
end
local base =
	"/etc/squeezeplay/userpath/StandaloneRadio/cache/stations/station-cache-NL"
local good = assert(
	refresh(
		encode({ item("a"), item("b"), item("c", "http://198.51.100.7:8000") })
	)
)
assert(
	good.count == 3
		and files[base .. ".jsonl"]:find("http://198.51.100.7:8000/", 1, true),
	'path-less URLs are cached as "/"'
)
local cached = assert(browser:loadCache("NL"))
assert(cached.count == 3 and files[base .. ".popular.jsonl"])
local data, meta = files[base .. ".jsonl"], files[base .. ".meta.json"]
local function unchanged(label)
	assert(
		files[base .. ".jsonl"] == data and files[base .. ".meta.json"] == meta,
		label
	)
	assert(
		not files[base .. ".jsonl.tmp"] and not files[base .. ".meta.json.tmp"],
		label .. " leaves no temp files"
	)
	assert(browser:loadCache("NL").count == 3, label)
end

-- An empty or non-array 200 response is a failure, not an empty country.
local result, err = refresh("{}")
assert(not result and err:find("no stations", 1, true))
unchanged("empty page")
result, err = refresh(encode({ error = "maintenance" }))
assert(not result and err == "invalid JSON")
unchanged("object response")

-- A failing data or metadata write never replaces the cache.
failWrite = function(path)
	return path:find("%.jsonl%.tmp$")
end
result, err = refresh(encode({ item("d") }))
assert(not result and err:find("write failed", 1, true))
unchanged("data write failure")
failWrite = function(path)
	return path:find("%.meta%.json%.tmp$")
end
result, err = refresh(encode({ item("d") }))
assert(not result and err:find("metadata", 1, true))
unchanged("metadata write failure")
failWrite = nil

-- A failed popular write must not leave the previous popular list behind.
failOpen = ".popular.jsonl.tmp"
assert(refresh(encode({ item("x"), item("y") })).count == 2)
failOpen = nil
assert(
	not files[base .. ".popular.jsonl"],
	"stale popular cache must be removed"
)
assert(browser:loadCache("NL").count == 2)

print(
	"Radio Browser refresh validation, atomic cache swap and popular cache invalidation passed"
)
