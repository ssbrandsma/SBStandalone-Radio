-- Logo, track-artwork and proxy-health fetches against doubles that model the
-- stock RequestHttp/SocketHttp dispatch (test/fixtures/jive-http.lua).
local http = dofile("test/fixtures/jive-http.lua")
local PNG = "\137PNG\r\n\026\n" .. string.rep("p", 100)
local files, removed, failWrites = {}, {}, false
--- Module loader for a stub lfs backed by the in-memory files table.
---@return table lfs Stub with mkdir and attributes.
package.preload.lfs = function()
	return {
		--- No-op lfs.mkdir stub.
		mkdir = function() end,
		--- Fake lfs.attributes: reports sizes and modes for in-memory files.
		---
		--- Paths without an extension are treated as existing directories.
		---@param path string File system path.
		---@param attr string Attribute name ("size" or "mode").
		---@return integer|string|nil value Size, "file", "directory", or nil.
		attributes = function(path, attr)
			if files[path] then
				return attr == "size" and #files[path] or "file"
			end
			if attr == "mode" and not path:find("%.%w+$") then
				return "directory"
			end
		end,
	}
end
--- Module loader for a stub jive.net.Process whose read does nothing.
---@return function constructor Returns a process stub.
package.preload["jive.net.Process"] = function()
	return function()
		return { read = function() end }
	end
end
--- Module loader for a stub Resolver that resolves each host to itself.
---@return table Resolver Stub module with new.
package.preload["applets.StandaloneRadio.Resolver"] = function()
	return {
		--- Creates a stub resolver instance.
		---@return table resolver Object with a synchronous resolve method.
		new = function()
			return {
				--- Calls back immediately with the host unchanged.
				---@param _ table Resolver instance (unused).
				---@param host string Host name to resolve.
				---@param callback fun(address: string) Receives the host as its
				---   address.
				resolve = function(_, host, callback)
					callback(host)
				end,
			}
		end,
	}
end
local fakeIO = {
	--- Fake io.open over the in-memory files table.
	---
	--- Write mode ("wb") starts an empty buffer that is committed to files on
	--- close unless failWrites is set; read mode returns nil for missing files.
	---@param path string File path.
	---@param mode string Open mode.
	---@return table|nil handle Fake file handle, or nil when the file is
	---   missing.
	open = function(path, mode)
		local handle = { buffer = mode == "wb" and "" or files[path] }
		if not handle.buffer then
			return nil
		end
		--- Appends data to the buffer, or fails like a full disk when
		--- failWrites is set.
		---@param data string Bytes to write.
		---@return table|nil handle The handle, or nil on simulated failure.
		---@return string|nil err Error message on simulated failure.
		function handle:write(data)
			if failWrites then
				return nil, "No space left on device"
			end
			self.buffer = self.buffer .. data
			return self
		end
		--- Returns the first count bytes of the buffer.
		---@param count integer Number of bytes to read.
		---@return string data Buffered bytes.
		function handle:read(count)
			return self.buffer:sub(1, count)
		end
		--- Closes the handle, committing a write-mode buffer unless failWrites
		--- is set.
		---@return boolean ok Always true.
		function handle:close()
			if mode == "wb" and not failWrites then
				files[path] = self.buffer
			end
			return true
		end
		return handle
	end,
}
local fakeOS = {
	time = os.time,
	--- Fake os.remove that records the path and deletes it from files.
	---@param path string File to remove.
	remove = function(path)
		removed[#removed + 1] = path
		files[path] = nil
	end,
	--- Fake os.rename that moves an entry within the files table.
	---@param from string Source path.
	---@param to string Destination path.
	---@return boolean ok Always true.
	rename = function(from, to)
		files[to], files[from] = files[from], nil
		return true
	end,
}
local realIO, realOS = io, os
io, os = fakeIO, fakeOS
assert(loadfile("applet/StandaloneRadio/LogoCache.lua"))("BoundedLogoCache")
io, os = realIO, realOS
local LogoCache = package.loaded.BoundedLogoCache
local log = { info = function() end, warn = function() end }
local failedChecks = 0
local cache = LogoCache.new({
	log = log,
	--- Fixed clock for the cache under test.
	---@return number now Always 0.
	clock = function()
		return 0
	end,
	httpsProxyStatus = {
		--- Counts proxy transport failures reported by the cache.
		transportFailed = function()
			failedChecks = failedChecks + 1
		end,
	},
	logoSearchClient = {
		--- Returns the logo search URL template.
		---@return string url Template containing {QUERY}.
		searchUrl = function()
			return "http://search.test/?q={QUERY}"
		end,
		--- Fake directory fetch that always reports no match.
		---@param _ table Client instance (unused).
		---@param url string Requested URL (unused).
		---@param callback fun(result: nil, err: string) Receives (nil, "no
		---   match").
		fetchDirectory = function(_, url, callback)
			callback(nil, "no match")
		end,
	},
})
--- Runs LogoCache:_download for station "s" and records its completion.
---@param url string Logo URL to download.
---@return integer calls Number of times the completion callback ran.
---@return string|nil result Path passed to the last completion, if any.
local function download(url)
	local calls, result = 0, nil
	cache:_download(
		{ id = "s", stationuuid = "s" },
		"s",
		url,
		"/tmp/s.tmp",
		function(path)
			calls = calls + 1
			result = path
		end
	)
	return calls, result
end
local DIR = "/etc/squeezeplay/userpath/StandaloneRadio/cache/logos/"

-- Empty 200 completes (stock concat mode never calls the sink for it).
http.routes["e.test:80/logo"] = { chunks = {} }
local calls, result = download("http://e.test/logo")
assert(calls == 1 and result == nil, "empty 200 must complete")

-- An empty favicon must not leave the station pending; fallback runs.
local done
cache:ensure({
	source = "radiobrowser",
	id = "r",
	stationuuid = "r",
	name = "R",
	favicon = "http://e.test/logo",
}, function(path)
	done = { path = path }
end)
assert(done and done.path == nil and not cache.pending.r and cache.negative.r)

-- HTTP -> HTTPS redirect is followed through the proxy with a fresh request.
http.routes["r.test:80/favicon"] = {
	status = 301,
	headers = { Location = "https://r.test/logo.png" },
	chunks = { "moved" },
}
http.routes["127.0.0.1:8765/https/r.test/logo.png"] =
	{ chunks = { PNG:sub(1, 50), PNG:sub(51) } }
calls, result = download("http://r.test/favicon")
assert(calls == 1 and result == DIR .. "s.png", tostring(result))
assert(files[DIR .. "s.png"] == PNG)

-- Redirect loops, local targets and hop limits fail once.
http.routes["l.test:80/a"] = { status = 302, headers = { Location = "/b" } }
http.routes["l.test:80/b"] = { status = 302, headers = { Location = "/a" } }
calls, result = download("http://l.test/a")
assert(calls == 1 and result == nil)
http.routes["l.test:80/local"] = {
	status = 302,
	headers = { Location = "http://127.0.0.1:9000/api/nowplaying" },
}
calls, result = download("http://l.test/local")
assert(calls == 1 and result == nil)
for i = 0, 6 do
	http.routes["l.test:80/" .. i] =
		{ status = 302, headers = { Location = "/" .. (i + 1) } }
end
calls, result = download("http://l.test/0")
assert(calls == 1 and result == nil)

-- A never-ending body is cut off at the size cap instead of buffered.
http.routes["big.test:80/stream"] = { endless = string.rep("x", 8192) }
calls, result = download("http://big.test/stream")
local socket = http.sockets[#http.sockets]
assert(
	calls == 1
		and result == nil
		and socket.closed
		and socket.delivered <= 512 * 1024 + 8192
)
http.routes["big.test:80/declared"] = {
	headers = { ["Content-Length"] = tostring(600 * 1024) },
	chunks = { "x" },
}
calls, result = download("http://big.test/declared")
assert(calls == 1 and result == nil and http.sockets[#http.sockets].closed)
-- The socket must not be closed inside headersSink or a body sink: stock
-- SocketHttp keeps using its receive request after they return.
assert(
	#http.taskErrors == 0,
	"stock read task broke: " .. tostring(http.taskErrors[1])
)

-- HTTP errors complete once; proxied failures trigger a health re-check.
http.routes["127.0.0.1:8765/https/x.test/missing.png"] =
	{ status = 404, chunks = { "a", "b" } }
calls, result = download("https://x.test/missing.png")
assert(calls == 1 and result == nil and failedChecks == 1)

-- A stalled server is ended by the wall-clock deadline.
http.routes["slow.test:80/logo"] = { hold = true }
calls, result = download("http://slow.test/logo")
assert(calls == 0)
http.fire(30000)
http.fire(1) -- sockets are closed on the next event-loop turn
assert(http.sockets[#http.sockets].closed)
http.sockets[#http.sockets].request.sink(nil, "late")
print(
	"Bounded logo fetch: empty 200, redirects, loops, size cap, errors and deadline passed"
)

-- A failed flash write never caches a truncated logo (N-09); a new format
-- replaces the other one instead of being shadowed by it (N-10).
files[DIR .. "s.png"] = PNG
http.routes["j.test:80/logo"] =
	{ chunks = { "\255\216\255" .. string.rep("j", 100) } }
failWrites = true
calls, result = download("http://j.test/logo")
assert(
	calls == 1
		and result == nil
		and files[DIR .. "s.png"] == PNG
		and not files[DIR .. "s.jpg"]
)
failWrites = false
calls, result = download("http://j.test/logo")
assert(
	result == DIR .. "s.jpg"
		and not files[DIR .. "s.png"]
		and cache:_knownPath("s") == DIR .. "s.jpg"
)
print("Logo write failures and format replacement passed")

-- HTTPS proxy health: an empty 200 or a stall still finishes the check.
local Status = require("applets.StandaloneRadio.HttpsProxyStatus")
local warnings = 0
local status = Status.new({
	log = log,
	--- Counts proxy-unavailable warnings.
	onUnavailable = function()
		warnings = warnings + 1
	end,
})
http.routes["127.0.0.1:8765/health"] = { chunks = {} }
status:check(false)
assert(
	not status.checking
		and status.checked
		and not status.available
		and warnings == 1
)
http.routes["127.0.0.1:8765/health"] = { chunks = { "status: OK\n" } }
status:check(true)
assert(not status.checking and status.available)
http.routes["127.0.0.1:8765/health"] = { hold = true }
status:check(true)
assert(status.checking)
http.fire(10000)
assert(not status.checking and not status.available)
http.routes["127.0.0.1:8765/health"] =
	{ status = 302, headers = { Location = "/health2" } }
status:check(true)
assert(not status.checking and not status.available)
print(
	"HTTPS proxy health completes for empty, stalled and redirected responses"
)

-- Track artwork: a newer title cancels the older lookup's socket.
--- Module loader for a stub json whose decode wraps the body as a picture.
---@return table json Stub with decode.
package.preload.json = function()
	return {
		--- Fake json.decode returning the raw body as the picture field.
		---@param body string Response body.
		---@return table data Table of the form { picture = body }.
		decode = function(body)
			return { picture = body }
		end,
	}
end
local Track = require("applets.StandaloneRadio.TrackArtwork")
local found = {}
local track = Track.new({
	log = log,
	--- Records each artwork URL reported by TrackArtwork.
	---@param _ any Station (unused).
	---@param _ any Lookup key (unused).
	---@param url string Artwork URL found.
	onArtworkUrl = function(_, _, url)
		found[#found + 1] = url
	end,
})
local base = "api.lms-community.org:80/music/track/"
http.routes[base .. "One/A/cover"] = { hold = true }
http.routes[base .. "Two/B/cover"] =
	{ chunks = { "http://cover.test/two.jpg" } }
local station = { id = "s" }
track:lookup(station, "A - One", 1)
local first = http.sockets[#http.sockets]
track:lookup(station, "B - Two", 1)
assert(first.closed and #found == 1 and found[1] == "http://cover.test/two.jpg")
http.routes[base .. "Three/C/cover"] = { hold = true }
track:lookup(station, "C - Three", 1)
local third = http.sockets[#http.sockets]
track:reset(station)
http.fire(1)
assert(third.closed and #found == 1)
assert(
	#http.taskErrors == 0,
	"stock read task broke: " .. tostring(http.taskErrors[1])
)
print("Track artwork lookups are bounded and superseded lookups are closed")
