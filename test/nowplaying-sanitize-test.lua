-- Base rejects invalid UTF-8, raw control bytes and oversized fields with 400.
-- The client must publish valid bounded text and must not resend a rejected
-- snapshot forever.
local root = "./applet/StandaloneRadio/"
--- Module loader that runs the real StreamMetadata.lua as a module file.
---@return table StreamMetadata Module registered in package.loaded.
package.preload["applets.StandaloneRadio.StreamMetadata"] = function()
	assert(loadfile(root .. "StreamMetadata.lua"))(
		"applets.StandaloneRadio.StreamMetadata"
	)
	return package.loaded["applets.StandaloneRadio.StreamMetadata"]
end
--- Module loader that runs the real UrlTransport.lua.
---@return table UrlTransport Module returned by the file.
package.preload["applets.StandaloneRadio.UrlTransport"] = function()
	return assert(loadfile(root .. "UrlTransport.lua"))()
end
--- Module loader for a stub json that passes tables through.
---@return table json Stub with encode and decode.
package.preload.json = function()
	return {
		--- Identity json.encode: requests keep their payload as a Lua table.
		---@param value any Value to encode.
		---@return any value The value unchanged.
		encode = function(value)
			return value
		end,
		--- Fake json.decode that accepts only tables.
		---@param value any Response body.
		---@return table|nil value The table, or nil for anything else.
		decode = function(value)
			return type(value) == "table" and value or nil
		end,
	}
end
package.loaded["applets.StandaloneRadio.StandaloneBaseNowPlaying"] = nil
--- Module loader that runs the real StandaloneBaseNowPlaying.lua.
---@return table StandaloneBaseNowPlaying Module registered in package.loaded.
package.preload["applets.StandaloneRadio.StandaloneBaseNowPlaying"] = function()
	assert(loadfile(root .. "StandaloneBaseNowPlaying.lua"))(
		"applets.StandaloneRadio.StandaloneBaseNowPlaying"
	)
	return package.loaded["applets.StandaloneRadio.StandaloneBaseNowPlaying"]
end
local api = require("applets.StandaloneRadio.StandaloneBaseNowPlaying")

--- Asserts two values are equal, reporting both on failure.
---@param actual any Observed value.
---@param expected any Expected value.
local function equal(actual, expected)
	assert(
		actual == expected,
		"expected " .. tostring(expected) .. ", got " .. tostring(actual)
	)
end
-- Same byte-structure rule as sbbase valid_utf8(), plus the JSON tokenizer's
-- rejection of raw control characters.
--- Checks a string the way Base does: well-formed UTF-8 lead/continuation byte
--- structure and no raw control characters.
---@param value any Value to check.
---@return boolean accepted True when Base would accept the string.
local function acceptedByBase(value)
	if type(value) ~= "string" or value:find("[%z\1-\31]") then
		return false
	end
	local i = 1
	while i <= #value do
		local b, n = value:byte(i), 0
		if b >= 0xc0 and b < 0xe0 then
			n = 1
		elseif b >= 0xe0 and b < 0xf0 then
			n = 2
		elseif b >= 0xf0 and b < 0xf8 then
			n = 3
		elseif b >= 0x80 then
			return false
		end
		for k = 1, n do
			local c = value:byte(i + k)
			if not c or c < 0x80 or c > 0xbf then
				return false
			end
		end
		i = i + n + 1
	end
	return true
end
--- Recursively asserts every string in a payload is accepted by Base.
---@param value any Payload table or scalar.
local function walk(value)
	if type(value) == "table" then
		for _, v in pairs(value) do
			walk(v)
		end
	elseif type(value) == "string" then
		assert(acceptedByBase(value), "Base would reject " .. value)
	end
end

local pending, requests, timers = {}, {}, {}
local client = api.new({
	--- Fake HTTP transport that records the request and queues its callback.
	---@param method string HTTP method (unused).
	---@param path string API path.
	---@param payload table|nil Request body.
	---@param callback function Completion callback, answered by respond.
	request = function(method, path, payload, callback)
		requests[#requests + 1] = { path = path, payload = payload }
		pending[#pending + 1] = callback
	end,
	--- Timer factory that records fake timers in timers.
	---@param delay number Timer delay in milliseconds.
	---@param callback function Timer callback.
	---@return table timer Fake timer.
	timerFactory = function(delay, callback)
		local timer = { delay = delay, callback = callback }
		--- Marks the fake timer as running.
		function timer:start()
			self.running = true
		end
		--- Marks the fake timer as stopped.
		function timer:stop()
			self.running = false
		end
		timers[#timers + 1] = timer
		return timer
	end,
})
--- Answers the oldest pending request.
---@param status integer HTTP status code.
---@param value table Response body passed as is.
local function respond(status, value)
	table.remove(pending, 1)(status, value, nil)
end
--- Counts running retry timers (excluding heartbeat and 15 s timers).
---@return integer count Number of armed retry timers.
local function retries()
	local count = 0
	for _, t in ipairs(timers) do
		if t.running and t.delay < 45000 and t.delay ~= 15000 then
			count = count + 1
		end
	end
	return count
end

local station =
	{ id = "caf\233", name = "Caf\233 FM\1", url = "http://example/live" }
client:activate(station, 1)
respond(
	201,
	{ success = true, session_id = "s", generation = 1, active = true }
)
local update = requests[#requests].payload
equal(update.station.name, "Caf\195\169 FM ")
walk(update)
respond(200, { success = true })

-- Latin-1/CP1252 ICY title with a control byte becomes valid UTF-8.
client:updateMetadata("Caf\233 del Mar - Ol\225\1\146Song\146", station, 1)
update = requests[#requests].payload
equal(update.track.artist, "Caf\195\169 del Mar")
equal(update.track.title, "Ol\195\161 \226\128\153Song\226\128\153")
walk(update)
respond(200, { success = true })

-- Valid UTF-8 is preserved; only control bytes are replaced.
client:updateMetadata("Beyonc\195\169 - Halo\9Live", station, 1)
equal(requests[#requests].payload.track.title, "Halo Live")
equal(requests[#requests].payload.track.artist, "Beyonc\195\169")
respond(200, { success = true })

-- Transcoding expands bytes; the result is bounded on a codepoint boundary.
client:updateMetadata(string.rep("\233", 300), station, 1)
update = requests[#requests].payload
equal(#update.track.title, 254)
walk(update)
respond(200, { success = true })

-- A 400 marks that revision as handled: no retry timer and no resend.
client:updateMetadata("Rejected", station, 1)
local count = #requests
respond(400, { success = false, error = "invalid_track" })
equal(#requests, count)
equal(retries(), 0)
-- The next change publishes normally; transient failures still retry.
client:updateMetadata("Accepted", station, 1)
equal(#requests, count + 1)
equal(requests[#requests].payload.track.title, "Accepted")
respond(500, { success = false })
equal(retries(), 1)
print(
	"Now Playing UTF-8 transcoding, control bytes, bounds and non-retryable 400 passed"
)

-- Oversized ids and content types would be rejected by Base's buffers.
local long = {
	id = string.rep("x", 300),
	name = "Long",
	source = "radiofeeds",
	url = "http://l/live",
}
local id = api.stationId(long)
assert(#id < 192 and id:match("^radio:id:%d+$"), id)
equal(api.stationId(long), id)
equal(
	api.stationId({ id = "short", name = "Short", url = "http://s/" }),
	"radio:short"
)
local pc = api.new({ request = function() end })
pc.station = {
	id = "e",
	name = "E",
	episode = true,
	enclosureType = string.rep("a", 80),
	url = "http://e/x.mp3",
}
pc.stationGeneration = 1
equal(pc:_snapshot().track.content_type, nil)
pc.station.enclosureType = "audio/mpeg"
equal(pc:_snapshot().track.content_type, "audio/mpeg")
print("Now Playing id and content_type bounds passed")

-- stream_url is exposed to LAN clients by Base; credentials and tokens are not.
pc.station = {
	id = "c",
	name = "C",
	url = "http://user:secret@stream.example/live?token=abc",
}
equal(pc:_snapshot().station.stream_url, "http://stream.example/live")
print("Now Playing stream_url redaction passed")
