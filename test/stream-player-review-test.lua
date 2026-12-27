-- Load the complete StreamPlayer module (Lua 5.4 supplies the firmware's
-- bitwise syntax) against doubles that follow stock Playback, SocketHttp and
-- RequestHttp contracts: Playback forwards RESP/DSCO through slimproto,
-- stopInternal disconnects with flush, HEAD bodies keep streaming until the
-- socket is closed, and SocketHttp:close reports the error to the request sink.
-- Each module env has no __index, matching Jive's module() without seeall.
--- Lua 5.2+ replacement for Jive's module() without package.seeall.
---
--- Registers a fresh module table in package.loaded and installs it as
--- the calling chunk's _ENV, so unlocalised globals resolve to nil exactly
--- as on the device.
---@param name string Module name to register.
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
--- Fake Jive Timer constructor that records each timer in `timers`.
---@param delay number Interval in milliseconds, matched by fire().
---@param callback function Timer callback.
---@param once boolean|nil True for a one-shot timer.
---@return table timer Fake timer with start/stop toggling `running`.
local function Timer(delay, callback, once)
	local t = { delay = delay, callback = callback, once = once }
	--- Marks the fake timer as running so fire() can trigger it.
	function t:start()
		self.running = true
	end
	--- Marks the fake timer as stopped.
	function t:stop()
		self.running = false
	end
	timers[#timers + 1] = t
	return t
end
--- Fires every running timer whose interval equals `delay`.
---
--- One-shot timers are stopped before their callback runs.
---@param delay number Timer interval in milliseconds to fire.
---@return integer fired Number of callbacks invoked.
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
--- Runs queued fake Jive tasks in FIFO order until the queue is empty.
local function runTasks()
	while #tasks > 0 do
		table.remove(tasks, 1)()
	end
end
--- Module loader returning the fake Timer constructor.
---@return function Timer Fake Timer constructor.
package.preload["jive.ui.Timer"] = function()
	return Timer
end
--- Module loader for a fake jive.ui.Task.
---
--- The constructor returns a task whose addTask queues `fn(obj)` in
--- `tasks` for runTasks().
---@return fun(name: string, obj: any, fn: function): table constructor Fake
---   Task constructor.
package.preload["jive.ui.Task"] = function()
	return function(_, obj, fn)
		return {
			--- Fake Task:addTask that queues the task body for runTasks().
			addTask = function()
				--- Queued task body that calls the task function with its
				--- object.
				tasks[#tasks + 1] = function()
					fn(obj)
				end
			end,
		}
	end
end
--- Module loader for a fake jive.ui.Framework.
---@return table Framework Module with wakeup and getTicks.
package.preload["jive.ui.Framework"] = function()
	return {
		--- No-op fake Framework.wakeup.
		wakeup = function() end,
		--- Fake Framework.getTicks with a frozen clock.
		---@return integer ticks Always 0.
		getTicks = function()
			return 0
		end,
	}
end
--- Module loader for a fake squeezeplay.stream.
---@return table stream Module with a no-op icyMetaInterval.
package.preload["squeezeplay.stream"] = function()
	return { icyMetaInterval = function() end }
end
--- Module loader for a fake squeezeplay.decode.
---@return table decode Module whose status returns `decodeStatus`.
package.preload["squeezeplay.decode"] = function()
	return {
		--- No-op fake decode.start.
		start = function() end,
		--- No-op fake decode.stop.
		stop = function() end,
		--- Fake decode.status returning the test-controlled decoder status.
		---@return table status Current value of `decodeStatus`.
		status = function()
			return decodeStatus
		end,
		--- No-op fake decode.resumeAudio.
		resumeAudio = function() end,
		--- No-op fake decode.pauseAudio.
		pauseAudio = function() end,
	}
end
--- Module loader for a fake jive.slim.Player.
---@return table Player Module returning `current` as local/current player.
package.preload["jive.slim.Player"] = function()
	return {
		--- Fake Player.getLocalPlayer returning the fixture's player.
		---@return table|nil player Current value of `current`.
		getLocalPlayer = function()
			return current
		end,
		--- Fake Player.getCurrentPlayer returning the fixture's player.
		---@return table|nil player Current value of `current`.
		getCurrentPlayer = function()
			return current
		end,
		--- No-op fake Player.setCurrentPlayer.
		setCurrentPlayer = function() end,
	}
end
--- Module loader for a fake Resolver backed by the `dns` table.
---@return table Resolver Module with a `new` constructor.
package.preload["applets.StandaloneRadio.Resolver"] = function()
	return {
		--- Creates a fake resolver instance.
		---@return table resolver Resolver consulting `dns`.
		new = function()
			return {
				--- Fake Resolver:resolve using the `dns` table.
				---
				--- Unknown hosts resolve to 10.0.0.1; a host mapped to false
				--- fails with
				--- "host not found". The callback runs synchronously.
				---@param _ table Resolver (unused).
				---@param host string Host name to look up.
				---@param callback fun(ip: string|nil, source: string|nil, err:
				---   string|nil) Receives the result.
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
--- Module loader for a fake OpmlClient that cannot resolve playlists.
---@return table OpmlClient Module with a `new` constructor.
package.preload["applets.StandaloneRadio.OpmlClient"] = function()
	return {
		--- Creates a fake OpmlClient instance.
		---@return table client Client whose resolutions all fail.
		new = function()
			return {
				--- Fake OpmlClient:resolveStation that fails with
				--- "unsupported".
				---@param _ table Client (unused).
				---@param _ table Station (unused).
				---@param callback fun(station: nil, err: string) Called
				---   synchronously.
				resolveStation = function(_, _, callback)
					callback(nil, "unsupported")
				end,
				--- No-op fake OpmlClient:cancelPlaylist.
				cancelPlaylist = function() end,
			}
		end,
	}
end
--- Module loader for a fake HlsMetadata.
---@return table HlsMetadata Module with a `new` constructor.
package.preload["applets.StandaloneRadio.HlsMetadata"] = function()
	return {
		--- Creates an inert HLS metadata poller.
		---@return table poller Object with no-op start and stop.
		new = function()
			return {
				--- No-op fake HlsMetadata:start.
				start = function() end,
				--- No-op fake HlsMetadata:stop.
				stop = function() end,
			}
		end,
	}
end
--- Module loader for a fake jive.net.RequestHttp that records requests.
---@return fun(sink: function, method: string, path: string, options: table):
---   table constructor Fake RequestHttp constructor.
package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path, options)
		local request =
			{ sink = sink, method = method, path = path, options = options }
		--- Returns the status the fake socket stored on the request.
		---@return integer|nil status HTTP status code, nil before headers.
		---@return string|nil line Status line such as "HTTP/1.0 200".
		function request:t_getResponseStatus()
			return self.status, self.statusLine
		end
		--- Returns the request's body sink.
		---@return function sink Sink passed to the constructor.
		function request:t_getResponseSink()
			return self.sink
		end
		--- Returns a short description of the request.
		---@return string text The method and path separated by a space.
		function request:t_getRequestString()
			return method .. " " .. path
		end
		requests[#requests + 1] = request
		return request
	end
end
-- A HEAD response that ignores HEAD semantics keeps sending audio; only
-- close() ends it. Responses are consumed in order, default 200 audio/mpeg.
--- Module loader for a fake jive.net.SocketHttp replaying `probes`.
---@return fun(jnt: table, ip: string, port: integer): table constructor Fake
---   SocketHttp constructor that records sockets.
package.preload["jive.net.SocketHttp"] = function()
	return function(_, ip, port)
		local socket = { ip = ip, port = port }
		--- Fake SocketHttp:fetch that answers with the next queued probe.
		---
		--- Defaults to 200 audio/mpeg. A response with `hold` set never
		--- answers;
		--- otherwise the status is stored on the request and headers are passed
		--- to headersSink. The body is never ended, as with servers that ignore
		--- HEAD semantics.
		---@param request table Fake RequestHttp.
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
		--- Fake SocketHttp:close that reports the close to the request sink
		--- once.
		---@param err string|nil Error reported to the sink; defaults to
		---   "closed".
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
--- Module loader returning the global fake chooser applet.
---@return table applet The global `chooser` table.
package.preload["applets.ChooseMusicSource.ChooseMusicSourceApplet"] = function()
	return chooser
end
jiveMain = {
	--- Fake jiveMain:getSoftPowerState; the player is always awake.
	---@return string state Always "on".
	getSoftPowerState = function()
		return "on"
	end,
}
jnt = {}

local StreamPlayer = require("applets.StandaloneRadio.StreamPlayer")

--- Resets all doubles and creates a StreamPlayer on a fresh fake Playback.
---
--- The fake Playback forwards RESP/DSCO packets through slimproto,
--- disconnects with flush on stopInternal and records connects; the
--- callbacks count selections, states, connections and cancellations.
---@return table player New StreamPlayer instance.
---@return table pb Fake Playback object.
---@return table log Recorded packets, connects, stops and callback counts.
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
	--- Fake slimproto send that records each packet in `log.sent`.
	---@param packet table Slimproto packet.
	---@return boolean ok Always true.
	function pb.slimproto:send(packet)
		log.sent[#log.sent + 1] = packet
		return true
	end
	--- Fake Playback header handler that forwards a RESP packet.
	---@param headers string Raw HTTP response headers.
	function pb:_streamHttpHeaders(headers)
		self.slimproto:send({ opcode = "RESP", headers = headers })
	end
	--- Fake Playback disconnect that drops the stream.
	---
	--- Sends a DSCO packet unless flushing or no reason is given; does nothing
	--- when no stream is open.
	---@param reason any|nil Disconnect reason code.
	---@param flush boolean|nil True for an intentional, silent disconnect.
	function pb:_streamDisconnect(reason, flush)
		if not self.stream then
			return
		end
		self.stream = nil
		if not flush and reason then
			self.slimproto:send({ opcode = "DSCO", reason = reason })
		end
	end
	--- Fake Playback:stopInternal that counts stops and flushes the stream.
	function pb:stopInternal()
		log.stops = log.stops + 1
		self:_streamDisconnect(nil, true)
	end
	--- Fake Playback:_streamConnect that opens a stream and logs the connect.
	---@param ip string Stream server IP address.
	---@param port integer Stream server port.
	function pb:_streamConnect(ip, port)
		self.stream = { ip = ip, port = port }
		log.connects[#log.connects + 1] =
			{ ip = ip, port = port, header = self.header }
	end
	for _, name in ipairs({ "_strm", "_cont", "_aude", "_audg" }) do
		--- No-op original strm/cont/aude/audg handler.
		pb[name] = function() end
	end
	current = {
		playback = pb,
		--- No-op fake Player:incrementSequenceNumber.
		incrementSequenceNumber = function() end,
		--- No-op fake Player:setPower.
		setPower = function() end,
	}
	local player = StreamPlayer.new({
		log = { info = function() end, warn = function() end },
		callbacks = {
			--- Fake onSelected callback counting selections in `log.selected`.
			onSelected = function()
				log.selected = log.selected + 1
			end,
			--- Fake onState callback appending each state to `log.states`.
			---@param _ table Station (unused).
			---@param state string New playback state.
			onState = function(_, state)
				log.states[#log.states + 1] = state
			end,
			--- Fake onConnected callback counting connections in
			--- `log.connected`.
			onConnected = function()
				log.connected = log.connected + 1
			end,
			--- No-op fake onMetadata callback.
			onMetadata = function() end,
			--- Fake onCancelPending callback counting calls in `log.cancelled`.
			onCancelPending = function()
				log.cancelled = log.cancelled + 1
			end,
		},
	})
	return player, pb, log
end
--- Returns the last element of a list.
---@param list table Array-like table.
---@return any item Last element, or nil when empty.
local function last(list)
	return list[#list]
end
--- Starts a station and drains the queued tasks.
---@param player table StreamPlayer instance.
---@param station table Station to start; start() must succeed.
local function play(player, station)
	assert(player:start(station))
	runTasks()
end

local failures = {}
--- Runs one named regression case and prints PASS or FAIL.
---
--- Failing case names are collected in `failures`.
---@param name string Case label.
---@param run function Case body; fails by raising an error.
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
		--- Fake SlimServer:getIpPort for an external LMS.
		---@return string ip "192.168.1.10".
		---@return integer port 9000.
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
	--- Module loader for an OwnershipHooks double whose record fails.
	---@return table OwnershipHooks Module with a `new` constructor.
	package.preload["applets.StandaloneBase.OwnershipHooks"] = function()
		return {
			--- Creates a registry that refuses to record hooks.
			---@return table registry Registry with failing record.
			new = function()
				return {
					--- Fake registry record that reports failure.
					---@return boolean ok Always false.
					record = function()
						return false
					end,
					--- Fake registry restore that reports success.
					---@return boolean ok Always true.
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
		--- Fake ownership gate that always allows starting.
		---@return boolean allowed Always true.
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
