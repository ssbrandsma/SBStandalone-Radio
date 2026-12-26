-- Execute production methods with controlled native status and stock Playback
-- event ordering. Lua 5.4 supplies the bitwise syntax used by firmware Lua.
local f = assert(
	io.open(underrun_source_path or "applet/StandaloneRadio/StreamPlayer.lua")
)
local source = f:read("*a")
f:close()
local function method(name)
	local first = assert(
		source:find("function StreamPlayer:" .. name .. "(", 1, true),
		name
	)
	local last = source:find("\nfunction StreamPlayer:", first + 1, true)
	return source:sub(first, last and last - 1 or #source)
end
StreamPlayer = {}
local current, status, resumes, pauses, forwarded, timers
Player = {
	getLocalPlayer = function()
		return current
	end,
	getCurrentPlayer = function()
		return current
	end,
}
decode = {
	status = function()
		return status
	end,
	resumeAudio = function()
		resumes = resumes + 1
	end,
	pauseAudio = function()
		pauses = pauses + 1
	end,
	dequeuePacket = function() end,
}
-- Optional cross-check against an unchanged official Playback.lua checkout.
-- The default suite remains self-contained and models the same event ordering.
local stock
if underrun_stock_path then
	local file = assert(io.open(underrun_stock_path))
	local text = file:read("*a")
	file:close()
	local code =
		"local decode=decode;local DECODE_RUNNING=1;local DECODE_UNDERRUN=2;local DECODE_ERROR=4;local DECODE_NOT_SUPPORTED=8;local DECODE_STOPPING=32;local Framework={getTicks=function() return 0 end};local log={info=function() end,debug=function() end,isDebug=function() return false end};"
	for _, name in ipairs({ "sendStatus", "_timerCallback", "_reconnect" }) do
		local first =
			assert(text:find("function " .. name .. "(", 1, true), name)
		local last = assert(text:find("\nfunction ", first + 1, true), name)
		code = code .. text:sub(first, last - 1) .. "\n"
	end
	stock = assert(
		load(
			code
				.. "return {sendStatus=sendStatus,tick=_timerCallback,reconnect=_reconnect}"
		)
	)()
end
Timer = function(_, callback)
	local t =
		{ callback = callback, start = function() end, stop = function() end }
	timers[#timers + 1] = t
	return t
end
local code =
	"local StreamPlayer=StreamPlayer;local decode=decode;local Player=Player;local Timer=Timer;local DECODE_UNDERRUN=2;local reconnectDelays={2000,5000};local UrlTransport={isHttps=function() return false end};local localPlayback=function() return fixturePlayer().playback,fixturePlayer() end;"
fixturePlayer = function()
	return current
end
for _, name in ipairs({
	"_resetAudioRecovery",
	"_resetWatchdog",
	"_isCurrent",
	"_audioRecoveryTick",
	"_cancelReconnect",
	"_scheduleReconnect",
	"_handleDisconnect",
	"_installHooks",
	"_begin",
	"start",
	"stop",
	"pause",
	"play",
}) do
	code = code .. method(name) .. "\n"
end
assert(load(code))()
local function fixture(episode)
	status = {
		audioState = 0,
		decodeState = 1,
		decodeFull = 4096,
		elapsed = 10000,
		decodeSize = 262144,
		tracksStarted = 1,
		outputTime = 1000,
	}
	resumes, pauses, forwarded, timers = 0, 0, {}, {}
	local pb = {
		decodeThreshold = 2048,
		sentOutputUnderrunEvent = false,
		stream = true,
		_streamHttpHeaders = function() end,
		_streamDisconnect = function() end,
		slimproto = {
			send = function(_, packet)
				forwarded[#forwarded + 1] = packet
				return true
			end,
		},
	}
	current = { playback = pb }
	if stock then
		pb.sendStatus = stock.sendStatus
		pb.tracksStarted = 1
		pb.statusTimestamp = 0
		pb._proxyAndStream = function() end
		pb.jnt = { cpuActive = function() end, networkActive = function() end }
	end
	local station =
		{ id = "one", url = "http://example.test/one", episode = episode }
	local p = setmetatable({
		generation = 1,
		stationGeneration = 1,
		retryIndex = 1,
		ownsPlayback = true,
		playbackActive = true,
		desiredStation = station,
		lastStation = station,
		log = { warn = function() end, info = function() end },
		callbacks = { onSelected = function() end },
		_isStandby = function()
			return false
		end,
		_standbyFence = function()
			return false
		end,
		_notifyState = function() end,
		_stopPlayback = function()
			pb.stream = nil
		end,
		_resolveStreamRedirect = function() end,
	}, { __index = StreamPlayer })
	p:_installHooks(pb)
	return p, pb
end
-- Stock Playback's status loop only emits STMo once per auto-pause. It clears
-- sentOutputUnderrunEvent on its healthy polls, which can occur between Radio
-- ticks. Its _reconnect may resend STMo with the marker already set.
local function underrun(pb)
	assert(
		not pb.sentOutputUnderrunEvent,
		"stock must observe healthy audio before a new episode"
	)
	status.audioState = 2
	if stock then
		stock.tick(pb)
	else
		decode:pauseAudio(0)
		pb.slimproto:send({ opcode = "STAT", event = "STMo" })
		pb.sentOutputUnderrunEvent = true
	end
end
local function healthy(pb)
	status.audioState = 0
	if stock then
		stock.tick(pb)
	else
		pb.sentOutputUnderrunEvent = false
	end
end
local function poll(p, n)
	for _ = 1, n or 1 do
		p:_audioRecoveryTick()
	end
end
local cases = 0
local function check(name, run)
	run()
	cases = cases + 1
	print("PASS underrun: " .. name)
end
check("normal playback never resumes", function()
	local p = fixture()
	poll(p, 20)
	assert(resumes == 0)
end)
check(
	"one recovery per episode, including delayed healthy observation",
	function()
		local p, pb = fixture()
		underrun(pb)
		poll(p)
		assert(resumes == 1)
		poll(p, 20)
		assert(resumes == 1, "latched underrun must not cause a resume loop")
		status.audioState = 0
		poll(p, 5)
		assert(resumes == 1, "pending stock marker is not a new episode")
		healthy(pb)
		poll(p)
		assert(not p.audioUnderrunRecovered)
	end
)
check("repeated underruns between recovery timer polls", function()
	local p, pb = fixture()
	underrun(pb)
	poll(p)
	assert(resumes == 1)
	healthy(pb) -- deliberately no Radio tick here
	underrun(pb)
	poll(p)
	assert(
		resumes == 2,
		"second auto-pause must recover without a healthy Radio tick"
	)
end)
check("twenty consecutive cycles, no uncontrolled resumes", function()
	local p, pb = fixture()
	for i = 1, 20 do
		healthy(pb)
		underrun(pb)
		poll(p, 10)
		assert(resumes == i)
	end
end)
check("threshold unchanged, insufficient buffered data waits", function()
	local p, pb = fixture()
	pb.decodeThreshold = 8192
	underrun(pb)
	for _, bytes in ipairs({ 0, 2048, 8192 }) do
		status.decodeFull = bytes
		poll(p, 5)
		assert(resumes == 0)
	end
	status.decodeFull = 8193
	poll(p, 10)
	assert(resumes == 1)
end)
check("SlimProto reconnect STMo resend does not rearm", function()
	local p, pb = fixture()
	underrun(pb)
	poll(p)
	for _ = 1, 10 do
		if stock then
			stock.reconnect(pb)
		else
			pb.slimproto:send({ opcode = "STAT", event = "STMo" })
		end
		poll(p)
	end
	assert(
		resumes == 1 and #forwarded == 11,
		"status forwarding must remain intact"
	)
end)
check("station change and new session discard old latch", function()
	local p, pb = fixture()
	underrun(pb)
	poll(p)
	assert(p.audioUnderrunRecovered)
	local generation = p.generation
	p:start({ id = "two", url = "http://example.test/two" })
	assert(p.generation > generation and not p.audioUnderrunRecovered)
	poll(p, 5)
	assert(resumes == 1, "resolving station must not resume old audio")
	-- Native startup establishes a fresh playback stream after resolution.
	p.pendingStation = nil
	p.playbackActive = true
	healthy(pb)
	underrun(pb)
	poll(p)
	assert(resumes == 2)
	-- A retired Playback instance must not rearm the current instance's latch.
	local replacement = {
		decodeThreshold = 2048,
		sentOutputUnderrunEvent = true,
		_streamHttpHeaders = function() end,
		_streamDisconnect = function() end,
		slimproto = {
			send = function()
				return true
			end,
		},
	}
	current.playback = replacement
	p:_installHooks(replacement)
	pb.sentOutputUnderrunEvent = false
	pb.slimproto:send({ opcode = "STAT", event = "STMo" })
	assert(
		p.audioUnderrunRecovered,
		"old Playback instance must not rearm current recovery"
	)
end)
check(
	"user pause stays paused and explicit play consumes stale recovery",
	function()
		local p, pb = fixture(true)
		underrun(pb)
		poll(p)
		p:pause()
		assert(
			p.paused and not p.audioUnderrunRecovered,
			"pause clears recovery immediately"
		)
		healthy(pb)
		underrun(pb)
		poll(p, 10)
		assert(resumes == 1)
		p:play()
		assert(resumes == 2 and not p.paused)
		poll(p, 10)
		assert(
			resumes == 2,
			"explicit play must not be repeated by a stale STMo"
		)
		healthy(pb)
		underrun(pb)
		poll(p)
		assert(resumes == 3)
	end
)
check("user stop and live radio pause never recover old audio", function()
	for _, action in ipairs({ "stop", "pause" }) do
		local p, pb = fixture()
		underrun(pb)
		poll(p)
		p[action](p)
		assert(
			not p.playbackActive
				and not p.desiredStation
				and not p.audioUnderrunRecovered
		)
		poll(p, 10)
		assert(resumes == 1)
		pb.slimproto:send({ opcode = "STAT", event = "STMo" })
		poll(p)
		assert(resumes == 1)
	end
end)
check("stream disconnect and reconnect clear stale state", function()
	local p, pb = fixture()
	underrun(pb)
	poll(p)
	p:_handleDisconnect(2, false)
	assert(not p.audioUnderrunRecovered and p.reconnectTimer)
	poll(p, 10)
	assert(resumes == 1)
	timers[#timers].callback()
	assert(not p.audioUnderrunRecovered and p.pendingStation)
	poll(p, 5)
	assert(resumes == 1)
	p.pendingStation = nil
	p.playbackActive = true
	healthy(pb)
	underrun(pb)
	poll(p)
	assert(resumes == 2)
end)
check("watchdog reconnect wait cannot resume the old stream", function()
	local p, pb = fixture()
	underrun(pb)
	p:_scheduleReconnect(p.desiredStation, p.generation)
	poll(p, 10)
	assert(resumes == 0 and not p.audioUnderrunRecovered)
end)
check("intentional stop and lost ownership fence recovery", function()
	local p, pb = fixture()
	underrun(pb)
	p.intentionalStop = true
	poll(p, 5)
	assert(resumes == 0)
	p.intentionalStop = false
	p.audioUnderrunRecovered = true
	p.ownership = {
		canStart = function()
			return false
		end,
	}
	poll(p, 5)
	assert(resumes == 0 and not p.audioUnderrunRecovered)
end)
check("raw underrun fallback retains one-shot protection", function()
	local p = fixture()
	status.audioState = 2
	poll(p, 20)
	assert(resumes == 1)
end)
print(
	cases
		.. " underrun recovery cases passed (controlled inputs, not hardware/audio measurements)"
)
