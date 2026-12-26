-- Deterministic Jive event-loop fixtures; no network or decoder required.
local requests, updates, timers = {}, {}, {}
local reply
--- Module loader for a stub json whose decode returns the canned reply.
---@return table json Stub with decode.
package.preload.json = function()
	return {
		--- Fake json.decode that ignores its input and returns reply.
		---@return table|nil event The event set by respond (or directly by the
		---   test).
		decode = function()
			return reply
		end,
	}
end
--- Module loader for a fake jive.net.RequestHttp that always reports 200.
---@return function constructor Builds a fake request from
---   (sink, method, path, options).
package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path, options)
		return {
			sink = sink,
			path = path,
			options = options,
			--- Reports a successful response status.
			---@return integer status Always 200.
			t_getResponseStatus = function()
				return 200
			end,
		}
	end
end
--- Module loader for a fake jive.net.SocketHttp that only records requests.
---@return function constructor Builds a fake socket.
package.preload["jive.net.SocketHttp"] = function()
	return function()
		return {
			--- Queues the request in requests; the test answers it later via
			--- respond.
			---@param _ table Fake socket (unused).
			---@param request table Fake request.
			fetch = function(_, request)
				requests[#requests + 1] = request
			end,
			--- No-op socket close.
			close = function() end,
		}
	end
end
--- Module loader for a fake jive.ui.Timer that records timers in timers.
---@return function constructor Builds a fake Timer from (delay, callback).
package.preload["jive.ui.Timer"] = function()
	return function(delay, callback)
		local timer = {
			callback = callback,
			delay = delay,
			--- No-op timer start; tests invoke timer.callback directly.
			start = function() end,
			--- Marks the fake timer as stopped.
			---@param self table Fake timer.
			stop = function(self)
				self.stopped = true
			end,
		}
		timers[#timers + 1] = timer
		return timer
	end
end
assert(loadfile("applet/StandaloneRadio/HlsMetadata.lua"))("HlsTest")
local generation, elapsed, clockReads = 1, 0, 0
local client = package.loaded.HlsTest.new({
	--- Reports whether a playback generation is still the current one.
	---@param g integer Generation to check.
	---@return boolean current True when g equals generation.
	current = function(g)
		return g == generation
	end,
	--- Returns the simulated decoder position and counts clock reads.
	---@return number|nil elapsed Decoder position in milliseconds, or nil.
	position = function()
		clockReads = clockReads + 1
		return elapsed
	end,
	--- Records each metadata event published by the client.
	---@param event table Metadata event.
	update = function(event)
		updates[#updates + 1] = event
	end,
})
local id = string.rep("a", 32)
assert(not client:start("invalid", 1))
assert(client:start(id, 1) and #requests == 1)
--- Completes a pending metadata request with the given event.
---
--- Advertises long-poll support via X-SB-Metadata-Wait, sets reply so the json
--- stub decodes to event, then delivers a body and EOF to the sink.
---@param request table Fake request captured by the socket.
---@param event table Event the response decodes to.
local function respond(request, event)
	request.options.headersSink({ ["X-SB-Metadata-Wait"] = "1" })
	reply = event
	request.sink("{}")
	request.sink(nil)
end
respond(
	requests[1],
	{ session = id, revision = 1, position_ms = 1000, title = "First" }
)
client:tick()
assert(
	#updates == 0 and #requests == 1,
	"download must not advance UI ahead of decoder"
)
elapsed = 1000
client:tick()
assert(#updates == 1)
assert(client.retry and client.retry.delay == 1)
client.retry.callback()
assert(#requests == 2 and requests[2].path:find("&wait=25", 1, true))
respond(
	requests[2],
	{ session = id, revision = 1, position_ms = 1000, title = "Duplicate" }
)
client:tick()
assert(#updates == 1)
local old = requests[#requests]
generation = 2
client:start(string.rep("b", 32), 2)
respond(old, { session = id, revision = 2, position_ms = 0, title = "Stale" })
assert(#updates == 1)
local current = requests[#requests]
respond(
	current,
	{ session = id, revision = 3, position_ms = 0, title = "Wrong session" }
)
assert(not client.pending)
client:tick()
current = requests[#requests]
respond(current, {
	session = string.rep("b", 32),
	revision = 1,
	position_ms = 2000,
	title = "Second",
})
elapsed = nil
client:tick()
assert(#updates == 1)
elapsed = 2000
client:tick()
assert(#updates == 2)
client:stop()
local count = #requests
client:tick()
assert(#requests == count and not client.session)
client:start(id, 2)
current = requests[#requests]
--- Makes this request report HTTP 404.
---@return integer status Always 404.
current.t_getResponseStatus = function()
	return 404
end
current.sink(nil, "HTTP 404")
assert(
	not client.session,
	"legacy RequestHttp error sink must retire missing sessions"
)
generation = 3
client:start(id, 2)
assert(not client.session, "obsolete generation cannot poll")
print(
	"HLS metadata timing, generation, duplicate and cancellation tests passed"
)

-- An unchanged stream owns one long poll and no decoder-position timer.
generation = 4
elapsed = 0
client:start(id, 4)
local idleReads = clockReads
respond(requests[#requests], { pending = true })
client.retry.callback()
local count = #requests
assert(not client.timer and client.busy and client.timeout.delay == 40000)
assert(requests[#requests].path:find("wait=25", 1, true))
assert(#requests == count)
assert(
	clockReads == idleReads,
	"idle transport must not sample the decoder clock"
)
-- Far-future events use one-shot remaining-time scheduling, not HTTP polling.
respond(
	requests[#requests],
	{ session = id, revision = 1, position_ms = 10000, title = "Future" }
)
assert(client.timer.delay == 5000 and not client.busy and not client.retry)
local before = #updates
client.timer.callback()
assert(
	#updates == before and client.timer.delay == 5000,
	"stalled clock must not publish"
)
elapsed = 9500
client.timer.callback()
assert(client.timer.delay == 500)
elapsed = 10000
client.timer.callback()
assert(#updates == before + 1)
client.retry.callback()
respond(
	requests[#requests],
	{ session = id, revision = 2, position_ms = 10000, title = "Second due" }
)
assert(
	updates[#updates].title == "Second due" and client.after == 2,
	"backlog must retain revision order"
)
client.retry.callback()
respond(
	requests[#requests],
	{ session = id, revision = 3, position_ms = 11000, title = "Later" }
)
elapsed = 0
client.timer.callback()
assert(not client.session, "clock reset must retire old timeline")
-- Compatibility: old Base gets non-wait requests with a slower idle fallback.
client:start(id, 4)
reply = { pending = true }
local legacy = requests[#requests]
legacy.sink("{}")
legacy.sink(nil)
assert(client.retry.delay == 5000 and not client.waitSupported)
client.retry.callback()
assert(not requests[#requests].path:find("wait=", 1, true))
client:stop()
-- Failures retry with bounded backoff, not a short fixed network poll.
client:start(id, 4)
for _, delay in ipairs({ 2000, 4000, 8000, 16000, 30000, 30000 }) do
	requests[#requests].sink(nil, "transport failed")
	assert(client.retry.delay == delay)
	client.retry.callback()
end
local outstanding = requests[#requests]
client:stop()
respond(
	outstanding,
	{ session = id, revision = 99, position_ms = 0, title = "Late" }
)
assert(not client.pending and not client.session)
local configured = package.loaded.HlsTest.new({ waitSeconds = 99 })
assert(configured.waitSeconds == 30)
print(
	"Long-poll idle traffic, one-shot synchronization, reset and legacy fallback tests passed"
)

-- A throwing update consumer does not stop polling.
local warned = 0
local failing = package.loaded.HlsTest.new({
	--- Treats every generation as current.
	---@return boolean current Always true.
	current = function()
		return true
	end,
	--- Returns a fixed decoder position.
	---@return number elapsed Always 5000 ms.
	position = function()
		return 5000
	end,
	--- Update consumer that always raises, to test error isolation.
	update = function()
		error("consumer failed")
	end,
	log = {
		--- Counts warnings logged by the client.
		warn = function()
			warned = warned + 1
		end,
	},
})
failing:start(id, 1)
respond(
	requests[#requests],
	{ session = id, revision = 1, position_ms = 1000, title = "Boom" }
)
assert(
	warned == 1 and failing.retry and failing.retry.delay == 1,
	"polling must continue after a consumer error"
)
failing.retry.callback()
assert(failing.busy)
failing:stop()
print("HLS metadata survives consumer errors")
