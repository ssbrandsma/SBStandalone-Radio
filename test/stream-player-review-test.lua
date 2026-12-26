-- Load the complete StreamPlayer module (Lua 5.4 supplies the firmware's
-- bitwise syntax) against doubles that follow stock Playback, SocketHttp and
-- RequestHttp contracts: Playback forwards RESP/DSCO through slimproto,
-- stopInternal disconnects with flush, HEAD bodies keep streaming until the
-- socket is closed, and SocketHttp:close reports the error to the request sink.
-- Each module env has no __index, matching Jive's module() without seeall.
function module(name)
	local M = { _NAME = name }
	M._M = M
	package.loaded[name] = M
	local f = debug.getinfo(2, "f").func
	for i = 1, math.huge do
		local key = debug.getupvalue(f, i)
		if not key then
			break
		end
		if key == "_ENV" then
			debug.setupvalue(f, i, M)
			break
		end
	end
end

local timers, tasks, dns, probes, sockets, requests = {}, {}, {}, {}, {}, {}
local current, decodeStatus
local function Timer(delay, callback, once)
	local t = { delay = delay, callback = callback, once = once }
	function t:start()
		self.running = true
	end
	function t:stop()
		self.running = false
	end
	timers[#timers + 1] = t
	return t
end
local function fire(delay)
	local fired = 0
	for _, t in ipairs(timers) do
		if t.running and t.delay == delay then
			if t.once then
				t.running = false
			end
			fired = fired + 1
			t.callback()
		end
	end
	return fired
end
local function runTasks()
	while #tasks > 0 do
		table.remove(tasks, 1)()
	end
end
package.preload["jive.ui.Timer"] = function()
	return Timer
end
package.preload["jive.ui.Task"] = function()
	return function(_, obj, fn)
		return {
			addTask = function()
				tasks[#tasks + 1] = function()
					fn(obj)
				end
			end,
		}
	end
end
package.preload["jive.ui.Framework"] = function()
	return {
		wakeup = function() end,
		getTicks = function()
			return 0
		end,
	}
end
package.preload["squeezeplay.stream"] = function()
	return { icyMetaInterval = function() end }
end
package.preload["squeezeplay.decode"] = function()
	return {
		start = function() end,
		stop = function() end,
		status = function()
			return decodeStatus
		end,
		resumeAudio = function() end,
		pauseAudio = function() end,
	}
end
package.preload["jive.slim.Player"] = function()
	return {
		getLocalPlayer = function()
			return current
		end,
		getCurrentPlayer = function()
			return current
		end,
		setCurrentPlayer = function() end,
	}
end
package.preload["applets.StandaloneRadio.Resolver"] = function()
	return {
		new = function()
			return {
				resolve = function(_, host, callback)
					local ip = dns[host]
					if ip == nil then
						ip = "10.0.0.1"
					end
					if ip then
						callback(ip, "test")
					else
						callback(nil, nil, "host not found")
					end
				end,
			}
		end,
	}
end
package.preload["applets.StandaloneRadio.OpmlClient"] = function()
	return {
		new = function()
			return {
				resolveStation = function(_, _, callback)
					callback(nil, "unsupported")
				end,
				cancelPlaylist = function() end,
			}
		end,
	}
end
package.preload["applets.StandaloneRadio.HlsMetadata"] = function()
	return {
		new = function()
			return {
				start = function() end,
				stop = function() end,
			}
		end,
	}
end
package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path, options)
		local request =
			{ sink = sink, method = method, path = path, options = options }
		function request:t_getResponseStatus()
			return self.status, self.statusLine
		end
		function request:t_getResponseSink()
			return self.sink
		end
		function request:t_getRequestString()
			return method .. " " .. path
		end
		requests[#requests + 1] = request
		return request
	end
end
-- A HEAD response that ignores HEAD semantics keeps sending audio; only
-- close() ends it. Responses are consumed in order, default 200 audio/mpeg.
package.preload["jive.net.SocketHttp"] = function()
	return function(_, ip, port)
		local socket = { ip = ip, port = port }
		function socket:fetch(request)
			self.request = request
			local response = table.remove(probes, 1)
				or {
					status = 200,
					headers = { ["Content-Type"] = "audio/mpeg" },
				}
			if response.hold then
				return
			end
			request.status, request.statusLine =
				response.status, "HTTP/1.0 " .. response.status
			request.options.headersSink(response.headers)
		end
		function socket:close(err)
			if self.closed then
				return
			end
			self.closed = true
			local sink = self.request and self.request:t_getResponseSink()
			if sink then
				sink(nil, err or "closed")
			end
		end
		sockets[#sockets + 1] = socket
		return socket
	end
end
chooser = { _doConnectPlayer = function() end, selectServer = function() end }
package.preload["applets.ChooseMusicSource.ChooseMusicSourceApplet"] = function()
	return chooser
end
jiveMain = {
	getSoftPowerState = function()
		return "on"
	end,
}
jnt = {}

local StreamPlayer = require("applets.StandaloneRadio.StreamPlayer")

local function fixture()
	timers, tasks, dns, probes, sockets, requests = {}, {}, {}, {}, {}, {}
	decodeStatus =
		{ audioState = 0, decodeState = 1, decodeFull = 0, bytesReceived = 0 }
	local log = {
		sent = {},
		connects = {},
		stops = 0,
		states = {},
		connected = 0,
		selected = 0,
		cancelled = 0,
	}
	local pb = { slimproto = {} }
	function pb.slimproto:send(packet)
		log.sent[#log.sent + 1] = packet
		return true
	end
	function pb:_streamHttpHeaders(headers)
		self.slimproto:send({ opcode = "RESP", headers = headers })
	end
	function pb:_streamDisconnect(reason, flush)
		if not self.stream then
			return
		end
		self.stream = nil
		if not flush and reason then
			self.slimproto:send({ opcode = "DSCO", reason = reason })
		end
	end
	function pb:stopInternal()
		log.stops = log.stops + 1
		self:_streamDisconnect(nil, true)
	end
	function pb:_streamConnect(ip, port)
		self.stream = { ip = ip, port = port }
		log.connects[#log.connects + 1] =
			{ ip = ip, port = port, header = self.header }
	end
	for _, name in ipairs({ "_strm", "_cont", "_aude", "_audg" }) do
		pb[name] = function() end
	end
	current = {
		playback = pb,
		incrementSequenceNumber = function() end,
		setPower = function() end,
	}
	local player = StreamPlayer.new({
		log = { info = function() end, warn = function() end },
		callbacks = {
			onSelected = function()
				log.selected = log.selected + 1
			end,
			onState = function(_, state)
				log.states[#log.states + 1] = state
			end,
			onConnected = function()
				log.connected = log.connected + 1
			end,
			onMetadata = function() end,
			onCancelPending = function()
				log.cancelled = log.cancelled + 1
			end,
		},
	})
	return player, pb, log
end
local function last(list)
	return list[#list]
end
local function play(player, station)
	assert(player:start(station))
	runTasks()
end

local failures = {}
local function check(name, run)
	local ok, err = pcall(run)
	print(
		(ok and "PASS " or "FAIL ")
			.. name
			.. (ok and "" or (": " .. tostring(err)))
	)
	if not ok then
		failures[#failures + 1] = name
	end
end

check(
	"B-04 control characters and spaces never reach the request line",
	function()
		for _, url in ipairs({
			"http://radio.test/a b",
			"http://radio.test/a\r\nX-Injected: 1",
			"http://radio\r\nX-Injected.test/live",
			"http://radio.test/a\tb",
		}) do
			local player, _, log = fixture()
			player:start({ id = "bad", url = url })
			runTasks()
			assert(#log.connects == 0, "stream connected with unsafe URL")
			for _, request in ipairs(requests) do
				assert(
					not request.path:find("[%c%s]"),
					"probe path carries unsafe characters"
				)
				assert(
					not tostring(request.options.headers.Host):find("[%c%s]"),
					"probe Host carries unsafe characters"
				)
			end
			assert(last(log.states) == "FAILED" and not player.ownsPlayback)
		end
		local player, _, log = fixture()
		play(player, { id = "ok", url = "http://radio.test/live?x=1" })
		assert(
			log.connects[1].header:find(
				"^GET /live%?x=1 HTTP/1%.0\r\nHost: radio%.test\r\n"
			)
		)
	end
)

check(
	"P-03 HTTP and ICY error responses are not PLAYING and back off",
	function()
		for _, response in ipairs({
			"HTTP/1.0 503 Service Unavailable\r\n\r\n",
			"ICY 401 Unauthorized\r\n\r\n",
			"HTTP/1.1 404 Not Found\r\nContent-Type: text/html\r\n\r\n",
		}) do
			local player, pb, log = fixture()
			local station = { id = "busy", url = "http://radio.test/live" }
			play(player, station)
			local delays = {}
			for attempt = 1, 4 do
				pb:_streamHttpHeaders(response)
				assert(
					last(log.states) ~= "PLAYING"
						and log.connected == 0
						and not player.playbackActive,
					response
				)
				pb:_streamDisconnect(0, false)
				assert(player.reconnectTimer, "failed response must retry")
				delays[attempt] = player.reconnectTimer.delay
				fire(player.reconnectTimer.delay)
				runTasks()
			end
			assert(
				delays[1] == 2000
					and delays[2] == 5000
					and delays[3] == 10000
					and delays[4] == 30000,
				"retries must back off: " .. table.concat(delays, ",")
			)
			pb:_streamHttpHeaders(
				"ICY 200 OK\r\nContent-Type: audio/mpeg\r\n\r\n"
			)
			assert(
				last(log.states) == "PLAYING"
					and player.playbackActive
					and player.retryIndex == 1
			)
		end
	end
)

check(
	"P-04 transport and DNS failures release ownership and the previous stream",
	function()
		for _, case in ipairs({
			{ url = "http://radio.test:8000" },
			{ url = "http://down.test/live", dns = "down.test" },
		}) do
			local player, pb, log = fixture()
			play(player, { id = "old", url = "http://radio.test/old" })
			assert(pb.stream and player.ownsPlayback)
			if case.dns then
				dns[case.dns] = false
			end
			local stops = log.stops
			player:start({ id = "new", url = case.url })
			runTasks()
			assert(last(log.states) == "FAILED", case.url)
			assert(
				not player.ownsPlayback
					and not player.pendingStation
					and not player.desiredStation
					and not player.playbackActive,
				"terminal failure left Radio owning playback"
			)
			assert(
				log.stops > stops and not pb.stream,
				"previous stream kept playing under FAILED"
			)
			assert(
				pb.slimproto:send({ opcode = "RESP" })
					and last(log.sent).opcode == "RESP",
				"LMS packets stay suppressed"
			)
		end
		-- DNS failure during a reconnect keeps retrying.
		local player, pb, log = fixture()
		play(player, { id = "live", url = "http://flaky.test/live" })
		pb:_streamHttpHeaders("HTTP/1.0 200 OK\r\n\r\n")
		dns["flaky.test"] = false
		pb:_streamDisconnect(2, false)
		fire(2000)
		runTasks()
		assert(
			player.ownsPlayback
				and player.reconnectTimer
				and last(log.states) == "RECONNECTING"
		)
	end
)

check("P-05 a failed station does not adopt the next native stream", function()
	local player, pb, log = fixture()
	probes[1] = { status = 200, headers = { ["Content-Type"] = "text/html" } }
	player:start({ id = "hls", url = "http://radio.test/live.m3u8", hls = true })
	runTasks()
	assert(last(log.states) == "FAILED" and not player.ownsPlayback)
	-- Base/LMS now starts its own stream through stock strm.
	pb.stream = {}
	pb:_streamHttpHeaders(
		"HTTP/1.0 200 OK\r\nContent-Type: audio/mpeg\r\nicy-metaint: 8192\r\n\r\n"
	)
	assert(
		last(log.states) == "FAILED"
			and log.connected == 0
			and not player.playbackActive
	)
	pb.slimproto:send({ opcode = "META", data = "StreamTitle='x';" })
	pb:_streamDisconnect(0, false)
	assert(
		not player.reconnectTimer and not player.ownsPlayback,
		"native stream end restarted the failed station"
	)
end)

check(
	"P-06 native redirects before Radio has ever played are left to LMS",
	function()
		local player, pb, log = fixture()
		fire(30000) -- watchdog installs hooks at boot
		assert(player.hookedPlayback == pb)
		pb.stream = {}
		pb:_streamHttpHeaders(
			"HTTP/1.1 302 Found\r\nLocation: http://cdn.test/next\r\n\r\n"
		)
		assert(
			last(log.sent).opcode == "RESP"
				and not player.reconnectTimer
				and #log.states == 0
		)
	end
)

check("P-08 redirects do not replace the selected station URL", function()
	local player, _, log = fixture()
	probes[1] = {
		status = 302,
		headers = { Location = "http://edge.test/live?token=abc" },
	}
	local station = { id = "lb", url = "http://lb.test/live" }
	play(player, station)
	assert(log.connects[1].header:find("token=abc", 1, true))
	assert(
		player:getCurrentStation().url == "http://lb.test/live",
		"transient URL exposed as current station"
	)
end)

check("P-09 redirect probe sockets are closed", function()
	local player, _, _ = fixture()
	probes[1] =
		{ status = 302, headers = { Location = "http://edge.test/live" } }
	play(player, { id = "lb", url = "http://lb.test/live" })
	fire(1)
	assert(#sockets == 2)
	for _, socket in ipairs(sockets) do
		assert(socket.closed, "finished probe socket left open")
	end
	probes[1] = { hold = true }
	player:start({ id = "slow", url = "http://slow.test/live" })
	player:stop()
	fire(1)
	assert(sockets[3].closed, "stop left the pending probe socket open")
end)

check("P-11 Play while playing keeps the stream", function()
	local player, pb, log = fixture()
	local station = { id = "live", url = "http://radio.test/live" }
	play(player, station)
	pb:_streamHttpHeaders("HTTP/1.0 200 OK\r\n\r\n")
	local generation, stops, selected =
		player.stationGeneration, log.stops, log.selected
	assert(player:play())
	runTasks()
	assert(
		player.stationGeneration == generation
			and log.stops == stops
			and log.selected == selected
			and pb.stream,
		"Play restarted an already playing stream"
	)
	player:stop()
	assert(
		player:play()
			and player.lastStation == station
			and log.selected == selected + 1
	)
end)

check("P-07 library selection cancels a pending Radio start", function()
	local player, pb, log = fixture()
	fire(30000)
	local external = {
		getIpPort = function()
			return "192.168.1.10", 9000
		end,
	}
	chooser._doConnectPlayer(chooser, current, external)
	assert(
		log.cancelled == 1,
		"non-owner handoff did not cancel pending selection"
	)
end)

check(
	"Old stream disconnect while resolving does not schedule a restart",
	function()
		local player, pb, log = fixture()
		play(player, { id = "old", url = "http://radio.test/old" })
		pb:_streamHttpHeaders("HTTP/1.0 200 OK\r\n\r\n")
		probes[1] = { hold = true }
		player:start({ id = "new", url = "http://radio.test/new" })
		pb:_streamDisconnect(2, false)
		assert(
			not player.reconnectTimer,
			"stale disconnect armed a restart of the new station"
		)
	end
)

check("P-13 ownership hook failures keep their diagnostic", function()
	package.preload["applets.StandaloneBase.OwnershipHooks"] = function()
		return {
			new = function()
				return {
					record = function()
						return false
					end,
					restore = function()
						return true
					end,
				}
			end,
		}
	end
	local player, pb = fixture()
	assert(player:configureOwnership({
		epoch = 1,
		canStart = function()
			return true
		end,
	}))
	local ok, err = pcall(player._installHooks, player, pb)
	assert(
		not ok
			and tostring(err):find(
				"ownership power hook recording failed",
				1,
				true
			),
		tostring(err)
	)
end)

assert(#failures == 0, "failed: " .. table.concat(failures, ", "))
print("StreamPlayer review regressions passed")
