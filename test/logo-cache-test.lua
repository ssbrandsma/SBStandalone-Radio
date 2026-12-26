-- Run with Lua 5.1: its module() environment reproduces the device failure.
local writes, completed, requests = {}, {}, {}
local responses = {}
--- Module loader for a stub lfs that reports every path as a directory.
---@return table lfs Stub with attributes.
package.preload["lfs"] = function()
	return {
		--- Fake lfs.attributes that treats every path as an existing directory.
		---@return string mode Always "directory".
		attributes = function()
			return "directory"
		end,
	}
end
--- Module loader for a jive.net.Process stub that fails if ever used.
---@return function constructor Raises "unexpected process" when called.
package.preload["jive.net.Process"] = function()
	return function()
		error("unexpected process")
	end
end
--- Module loader for a fake jive.net.RequestHttp that always reports 200.
---@return function constructor Builds a fake request from (sink, method, path,
---   options).
package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path, options)
		return {
			sink = sink,
			options = options,
			--- Reports a successful response status.
			---@return integer status Always 200.
			t_getResponseStatus = function()
				return 200
			end,
		}
	end
end
--- Module loader for a stub Resolver that resolves every host to 127.0.0.1.
---@return table Resolver Stub module with new.
package.preload["applets.StandaloneRadio.Resolver"] = function()
	return {
		--- Creates a stub resolver instance.
		---@return table resolver Object with a synchronous resolve method.
		new = function()
			return {
				--- Calls back immediately with 127.0.0.1.
				---@param _ table Resolver instance (unused).
				---@param host string Host name (unused).
				---@param callback fun(address: string) Receives "127.0.0.1".
				resolve = function(_, host, callback)
					callback("127.0.0.1")
				end,
			}
		end,
	}
end
-- The real UrlTransport; the Base SVG service renders only explicit SVG requests.
appletManager = {
	--- Fake appletManager:callService for the Base SVG renderer.
	---
	--- Returns a rendered-PNG URL when a MIME type is given (explicit SVG
	--- request), otherwise the original URL.
	---@param _ table appletManager (unused).
	---@param name string Service name (unused).
	---@param url string Logo URL.
	---@param w integer Requested width (unused).
	---@param h integer Requested height (unused).
	---@param mime string|nil Source MIME type.
	---@return string url Rendered or original URL.
	callService = function(_, name, url, w, h, mime)
		return mime and "http://127.0.0.1/rendered.png" or url
	end,
}
--- Module loader for a fake jive.net.SocketHttp that replays responses.
---@return function constructor Builds a fake socket.
package.preload["jive.net.SocketHttp"] = function()
	return function()
		return {
			--- Records the request and answers it with the next queued
			--- response.
			---
			--- Delivers headers, then body (or error), then EOF; asserts a
			--- response is queued.
			---@param _ table Fake socket (unused).
			---@param request table Fake request.
			fetch = function(_, request)
				requests[#requests + 1] = request
				local response = table.remove(responses, 1)
				assert(response, "unexpected request")
				request.options.headersSink(response.headers)
				request.sink(response.body, response.err)
				request.sink(nil, nil)
			end,
		}
	end
end

local realIO, realOS = io, os
io = {
	--- Fake io.open returning a write-only handle that records into writes.
	---@return table handle Fake file handle.
	open = function()
		return {
			--- Records written bytes in writes.
			---@param self table Fake file handle.
			---@param bytes string Bytes to write.
			---@return table handle The handle.
			write = function(self, bytes)
				writes[#writes + 1] = bytes
				return self
			end,
			--- Closes the fake handle.
			---@return boolean ok Always true.
			close = function()
				return true
			end,
		}
	end,
}
os = {
	--- No-op os.remove stub.
	remove = function() end,
	--- Fake os.rename that always succeeds.
	---@return boolean ok Always true.
	rename = function()
		return true
	end,
}
local cacheModule =
	assert(loadfile("applet/StandaloneRadio/LogoCache.lua"))("LogoCacheTest")
-- Lua 5.1 module files register exports in package.loaded, not a return value.
cacheModule = package.loaded.LogoCacheTest
io, os = realIO, realOS
local cache = cacheModule.new({
	log = { warn = function() end },
	--- Fixed clock for the cache under test.
	---@return number now Always 0.
	clock = function()
		return 0
	end,
})
--- Replaces the real finish step: records the path and calls back with it.
---@param _ table Cache (unused).
---@param station table Station being cached (unused).
---@param path string Downloaded temporary path.
---@param callback fun(path: string) Completion callback.
cache._finishDownload = function(_, station, path, callback)
	completed[#completed + 1] = path
	callback(path)
end
--- Runs LogoCache:_download for a fixed station into "temporary-logo".
---@return string|nil result Path passed to the completion, or nil on failure.
local function download()
	local result
	cache.active.station = true
	cache:_download(
		{ stationuuid = "station" },
		"station",
		"http://example.com/logo",
		"temporary-logo",
		function(path)
			result = path
		end
	)
	return result
end
responses =
	{ { headers = { ["Content-Type"] = "image/png" }, body = "PNG unchanged" } }
assert(download() == "temporary-logo")
assert(writes[1] == "PNG unchanged" and cache.active.station == nil)
responses = {
	{
		headers = { ["content-type"] = "image/svg+xml; charset=utf-8" },
		body = "<svg/>",
	},
	{ headers = { ["Content-Type"] = "image/png" }, body = "rendered PNG" },
}
assert(download() == "temporary-logo")
assert(writes[2] == "rendered PNG" and #requests == 3)
responses = { { headers = {}, err = "timeout" } }
assert(download() == nil and cache.active.station == nil)
responses = {
	{ headers = { ["Content-Type"] = "image/jpeg" }, body = "JPEG unchanged" },
}
assert(download() == "temporary-logo" and writes[3] == "JPEG unchanged")
--- No-op info logger installed before the TuneIn check.
cache.log.info = function() end
responses =
	{ { headers = { ["Content-Type"] = "image/png" }, body = "TuneIn PNG" } }
local tuneinLogo
cache:ensure({
	source = "tunein",
	id = "tunein:s1",
	stationuuid = "tunein-s1",
	favicon = "http://example.com/logo",
}, function(path)
	tuneinLogo = path
end)
assert(tuneinLogo and writes[4] == "TuneIn PNG")
print("LogoCache PNG/JPEG, SVG MIME retry and failure/retry tests passed")
