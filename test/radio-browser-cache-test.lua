-- RadioBrowser refresh against an in-memory filesystem and HTTP double.
local files, failWrite, failOpen, responses = {}, nil, nil, {}
local realIo, realOs = io, os
--- Creates a fake read-only file handle over an in-memory string.
---@param content string Full file contents.
---@return table handle Handle supporting read, lines and close.
local function reader(content)
	local position = 1
	return {
		--- Fake file:read supporting "*a" (rest of file) and line reads.
		---@param _ table Handle (unused).
		---@param mode string "*a" for the remainder; anything else reads a
		---   line.
		---@return string|nil text Remaining text or the next line; nil at EOF.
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
		--- Fake file:lines returning an iterator over the remaining lines.
		---@param self table Handle.
		---@return fun(): string|nil iterator Yields lines until EOF (nil).
		lines = function(self)
			return function()
				return self:read("*l")
			end
		end,
		--- Fake file:close for the reader.
		---@return boolean ok Always true.
		close = function()
			return true
		end,
	}
end
local fakeIo = {
	--- Fake io.open backed by the in-memory `files` table.
	---
	--- Returns nil for paths matching `failOpen`. Read modes return a reader
	--- over the stored content (nil/false when missing); write modes truncate
	--- the file and return a writer whose writes may fail via `failWrite`.
	---@param path string File path.
	---@param mode string Open mode such as "r" or "w".
	---@return table|nil handle Reader or writer handle, or nil on failure.
	open = function(path, mode)
		if failOpen and path:find(failOpen, 1, true) then
			return nil
		end
		if mode:sub(1, 1) == "r" then
			return files[path] and reader(files[path])
		end
		files[path] = ""
		local writer = {}
		--- Appends the arguments to the in-memory file.
		---
		--- Fails with a disk-full error when `failWrite(path)` is truthy.
		---@param ... string Chunks to append.
		---@return table|nil handle The writer on success, nil on failure.
		---@return nil|string err "No space left on device" on failure.
		function writer:write(...)
			if failWrite and failWrite(path) then
				return nil, "No space left on device"
			end
			files[path] = files[path] .. table.concat({ ... })
			return self
		end
		--- Fake file:close for the writer.
		---@return boolean ok Always true.
		function writer:close()
			return true
		end
		return writer
	end,
}
local fakeOs = {
	time = realOs.time,
	--- Fake os.remove that deletes an in-memory file.
	---@param path string File path.
	---@return boolean ok Always true.
	remove = function(path)
		files[path] = nil
		return true
	end,
	--- Fake os.rename moving an in-memory file to a new path.
	---@param from string Existing path.
	---@param to string Destination path, overwritten if present.
	---@return boolean|nil ok True on success, nil when `from` is missing.
	rename = function(from, to)
		if not files[from] then
			return nil
		end
		files[to] = files[from]
		files[from] = nil
		return true
	end,
}
--- Serialises a value as a Lua table constructor string.
---
--- Stands in for json.encode; the matching fake decode evaluates the text
--- with loadstring, so tests can round-trip station lists.
---@param value any String, number, boolean or (nested) table.
---@return string text Lua literal representation.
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
--- Module loader for a fake json module based on Lua literals.
---@return table json Module with encode and decode.
package.preload.json = function()
	return {
		encode = encode,
		--- Fake json.decode that evaluates text produced by encode().
		---@param text string Encoded value.
		---@return any value Decoded value; raises an error on invalid input.
		decode = function(text)
			return assert(loadstring("return " .. text))()
		end,
	}
end
--- Module loader for a fake lfs over the in-memory files.
---@return table lfs Module with mkdir and attributes.
package.preload.lfs = function()
	return {
		--- No-op fake lfs.mkdir.
		mkdir = function() end,
		--- Fake lfs.attributes reporting whether an in-memory file exists.
		---@param path string File path.
		---@return string|nil mode "file" when the file exists, otherwise nil.
		attributes = function(path)
			return files[path] and "file" or nil
		end,
	}
end
--- Module loader for a fake jive.ui.Timer with inert timers.
---@return fun(): table constructor Timer constructor.
package.preload["jive.ui.Timer"] = function()
	return function()
		return { start = function() end, stop = function() end }
	end
end
--- Module loader for a fake jive.net.RequestHttp.
---@return fun(sink: function, method: string, path: string): table constructor
---   Request constructor keeping sink and path.
package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path)
		return { sink = sink, path = path }
	end
end
--- Module loader for a fake jive.net.SocketHttp replaying `responses`.
---@return fun(): table constructor Socket constructor.
package.preload["jive.net.SocketHttp"] = function()
	return function()
		return {
			--- Fake SocketHttp:fetch that delivers the next canned response
			--- body.
			---
			--- Calls the sink with nil first, then with the next entry of
			--- `responses`; raises an error when no response is queued.
			---@param _ table Socket (unused).
			---@param request table Fake request with sink and path.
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
--- Module loader for a fake Resolver that maps every host to 203.0.113.1.
---@return table Resolver Module with a `new` constructor.
package.preload["applets.StandaloneRadio.Resolver"] = function()
	return {
		--- Creates a fake resolver instance.
		---@return table resolver Resolver answering 203.0.113.1.
		new = function()
			return {
				--- Fake Resolver:resolve that immediately reports 203.0.113.1.
				---@param _ table Resolver (unused).
				---@param host string Host name (ignored).
				---@param callback fun(address: string) Called synchronously.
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
--- Builds a Radio Browser API station record.
---@param id string Station UUID, also used in the name and default URL.
---@param url string|nil Stream URL; defaults to http://example.org/<id>.
---@return table station API-style station record (MP3, last check ok).
local function item(id, url)
	return {
		name = "Station " .. id,
		stationuuid = id,
		codec = "MP3",
		url = url or "http://example.org/" .. id,
		lastcheckok = 1,
	}
end
--- Runs browser:refresh("NL") against a single canned response body.
---@param body string Response body to serve.
---@return table|nil directory Refreshed directory on success.
---@return string|nil err Failure message on error.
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
--- Asserts that the previous good NL cache survived a failed refresh.
---
--- Checks that data and metadata files are byte-identical, that no .tmp
--- files remain and that the cache still loads three stations.
---@param label string Scenario name used in assertion messages.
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
--- Write-failure predicate that fails writes to the data temp file.
---@param path string Path being written.
---@return integer|nil match Truthy when the path ends in .jsonl.tmp.
failWrite = function(path)
	return path:find("%.jsonl%.tmp$")
end
result, err = refresh(encode({ item("d") }))
assert(not result and err:find("write failed", 1, true))
unchanged("data write failure")
--- Write-failure predicate that fails writes to the metadata temp file.
---@param path string Path being written.
---@return integer|nil match Truthy when the path ends in .meta.json.tmp.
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
