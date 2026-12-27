local error, pairs, pcall, setmetatable, tonumber, tostring, type =
	error, pairs, pcall, setmetatable, tonumber, tostring, type
local require = require
local appletManager = appletManager
local jiveMain = jiveMain

local math = require("math")
local string = require("string")

local Player = require("jive.slim.Player")
local RequestHttp = require("jive.net.RequestHttp")
local Resolver = require("applets.StandaloneRadio.Resolver")
local SocketHttp = require("jive.net.SocketHttp")
local Stream = require("squeezeplay.stream")
local Framework = require("jive.ui.Framework")
local Task = require("jive.ui.Task")
local Timer = require("jive.ui.Timer")
local UrlTransport = require("applets.StandaloneRadio.UrlTransport")
local OpmlClient = require("applets.StandaloneRadio.OpmlClient")
local HlsMetadata = require("applets.StandaloneRadio.HlsMetadata")
local decode = require("squeezeplay.decode")
local jnt = jnt

module(...)

local StreamPlayer = {}
StreamPlayer.__index = StreamPlayer
local reconnectDelays = { 2000, 5000, 10000, 30000 }
local WATCHDOG_INTERVAL = 30000
local WATCHDOG_STALL_POLLS = 2
local MAX_STREAM_REDIRECTS = 5
local AUDIO_RECOVERY_INTERVAL = 1000
local POWER_KEEPALIVE_INTERVAL = 5 * 60 * 1000
local DECODE_UNDERRUN = (1 << 1)

local CODEC_DECODERS = {
	["aac_mp4"] = {
		mode = "a",
		accept = "audio/mp4,audio/x-m4a,*/*",
		sampleSize = "5",
	},
	-- For AAC mode, SqueezePlay overloads the first PCM parameter with the
	-- transport type. Radio Browser's raw AAC streams use ADTS (type 2).
	["aac"] = {
		mode = "a",
		accept = "audio/aac,audio/aacp,*/*",
		sampleSize = "2",
	},
	["aac+"] = {
		mode = "a",
		accept = "audio/aacp,audio/aac,*/*",
		sampleSize = "2",
	},
	["ogg"] = { mode = "o", accept = "audio/ogg,application/ogg,*/*" },
	["flac"] = { mode = "f", accept = "audio/flac,audio/x-flac,*/*" },
	["flc"] = { mode = "f", accept = "audio/flac,audio/x-flac,*/*" },
	["aif"] = {
		mode = "p",
		accept = "audio/aiff,audio/x-aiff,*/*",
		sampleSize = "1",
		sampleRate = "3",
		channels = "2",
		endianness = "0",
	},
	["aiff"] = {
		mode = "p",
		accept = "audio/aiff,audio/x-aiff,*/*",
		sampleSize = "1",
		sampleRate = "3",
		channels = "2",
		endianness = "0",
	},
	["pcm"] = {
		mode = "p",
		accept = "audio/L16,audio/L24,audio/wav,*/*",
		sampleSize = "1",
		sampleRate = "3",
		channels = "2",
		endianness = "1",
	},
	["mp3"] = { mode = "m", accept = "audio/mpeg,*/*" },
}

--- Picks the decoder settings for a station's codec.
---
--- The codec name is lower-cased and trimmed; unknown or missing codecs
--- fall back to MP3.
---
---@param station table|nil Station whose `codec` field selects the decoder.
---@return table decoder Entry from CODEC_DECODERS (mode, Accept header and
---  optional PCM parameters).
local function decoderFor(station)
	local codec = string.lower(tostring(station and station.codec or "mp3"))
	codec = string.gsub(codec, "^%s*(.-)%s*$", "%1")
	return CODEC_DECODERS[codec] or CODEC_DECODERS["mp3"]
end

--- Finds the native Playback instance of the local player.
---
--- Uses the local player, falling back to the current player.
---
---@return table|nil playback Player Playback instance, or nil on error.
---@return table|nil player The player found, or nil when there is none.
---@return string|nil err Reason when no playback is available.
local function localPlayback()
	local player = Player:getLocalPlayer() or Player:getCurrentPlayer()
	if not player then
		return nil, nil, "no local player"
	end
	if not player.playback then
		return nil, player, "local player has no playback instance"
	end
	return player.playback, player
end

--- Creates a stream player and starts its background timers.
---
--- Starts the stall watchdog, audio underrun recovery and power keepalive
--- timers.
---
---@param options table `log`, `callbacks` (onState, onSelected,
---  onConnected, onMetadata and optional onPosition, onTimedMetadata,
---  onCancelPending, onHandoff), optional `lastStation` and
---  `httpsProxyStatus`.
---@return table player New StreamPlayer in the STOPPED state.
function new(options)
	local player = setmetatable({
		log = options.log,
		callbacks = options.callbacks,
		lastStation = options.lastStation,
		retryIndex = 1,
		redirectCount = 0,
		generation = 0,
		stationGeneration = 0,
		state = "STOPPED",
		watchdogStalls = 0,
		audioUnderrunRecovered = false,
		ownsPlayback = false,
		resumeAfterStop = false,
		httpsProxyStatus = options.httpsProxyStatus,
	}, StreamPlayer)
	player.resolver = Resolver.new({
		log = options.log,
	})
	player:_startWatchdog()
	player:_startAudioRecovery()
	player:_startPowerKeepalive()
	return player
end

--- Reports whether the device is in soft-power standby.
---
---@return boolean standby True when powered off or the power state cannot
---  be read; false when jiveMain has no power state API.
function StreamPlayer:_isStandby()
	if not jiveMain or type(jiveMain.getSoftPowerState) ~= "function" then
		return false
	end
	local ok, state = pcall(function()
		return jiveMain:getSoftPowerState()
	end)
	return not ok or state == "off"
end

-- Standby is explicit stop intent, never an underrun to recover. Invalidate
-- pending DNS/redirect/reconnect callbacks and retain only lastStation for a
-- later explicit Play; waking the UI alone must not restart a stream.
--- Cancels all radio activity while the device is in standby.
---
--- When in standby, stops owned playback and invalidates pending
--- resolution, reconnects and watchdog/recovery state, keeping only
--- lastStation for a later explicit Play.
---
---@return boolean standby True when in standby (callers must bail out).
function StreamPlayer:_standbyFence()
	if not self:_isStandby() then
		return false
	end
	if
		self.ownsPlayback
		or self.desiredStation
		or self.pendingStation
		or self.reconnectTimer
		or self.playbackActive
	then
		if self.ownsPlayback then
			self:stop("STOPPED")
		end
		self.generation = self.generation + 1
		self:_cancelReconnect()
		self.desiredStation = nil
		self.pendingStation = nil
		self.playbackActive = false
		self:_resetWatchdog()
		self:_resetAudioRecovery()
	end
	return true
end

--- Checks whether an asynchronous step may still act for a station.
---
---@param generation integer Generation captured when the step started.
---@param station table Station the step is working on.
---@return boolean current True when awake, ownership allows starting, and
---  both generation and desired station are unchanged.
function StreamPlayer:_isCurrent(generation, station)
	return not self:_isStandby()
		and (not self.ownership or self.ownership:canStart())
		and self.generation == generation
		and self.desiredStation == station
end

--- Records a playback state and reports it through the onState callback.
---
---@param station table Station the state applies to.
---@param state string State name, e.g. "PLAYING" or "RECONNECTING".
---@param show boolean Whether the UI should show the state prominently.
function StreamPlayer:_notifyState(station, state, show)
	self.state = state
	self.callbacks.onState(station, state, show, self.stationGeneration)
end

--- Clears the stall watchdog's byte counter and stall count.
function StreamPlayer:_resetWatchdog()
	self.watchdogBytes = nil
	self.watchdogStalls = 0
end

--- Re-arms one-shot audio underrun recovery.
function StreamPlayer:_resetAudioRecovery()
	self.audioUnderrunRecovered = false
end

--- Copies a station with its URL replaced by an HTTP(S) redirect target.
---
---@param station table Station to copy.
---@param location string Absolute redirect URL (Location header).
---@return table|nil station Copy with host, port, path, scheme and URLs
---  updated, or nil when the location is not an absolute http(s) URL.
local function redirectedStation(station, location)
	local scheme, host, port, path =
		string.match(location, "^(https?)://([^:/]+):?(%d*)(/.*)$")
	if not host then
		return nil
	end
	local copy = {}
	for key, value in pairs(station) do
		copy[key] = value
	end
	copy.host = host
	copy.port = tonumber(port) or (scheme == "https" and 443 or 80)
	copy.path = path
	copy.scheme = scheme
	copy.url = location
	copy.url_resolved = location
	return copy
end

--- Builds the network target for a station's stream request.
---
--- HLS stations are routed via the local HLS proxy URL; HTTPS via the
--- configured transport. Rejects paths or hosts with spaces or control
--- characters, which would corrupt the raw HTTP request.
---
---@param station table|nil Station to connect to.
---@param log table Logger passed to UrlTransport.
---@return table|nil station Copy with host, port, path, hostHeader and
---  transportUrl set, or nil on error.
---@return string|nil err Reason when no target could be built.
local function transportStation(station, log)
	local url = station and station.url
	if station and station.hls then
		url = UrlTransport.hlsUrl(url)
	end
	local target, err = UrlTransport.forRequest(url, log)
	if not target then
		return nil, err
	end
	-- The path and Host are written verbatim into the HTTP request.
	if string.find(target.path .. target.hostHeader, "[%c%s]") then
		return nil, "URL contains control or space characters"
	end
	local copy = {}
	for key, value in pairs(station) do
		copy[key] = value
	end
	copy.host, copy.port, copy.path = target.host, target.port, target.path
	copy.hostHeader = target.hostHeader
	copy.transportUrl = target.url
	return copy
end

--- Finds the Location header in a response header table.
---
---@param headers table|nil Header name/value table (any name case).
---@return string|nil location The Location value, or nil when absent.
local function responseLocation(headers)
	for name, value in pairs(headers or {}) do
		if string.lower(name) == "location" then
			return value
		end
	end
	return nil
end

-- Stock SocketHttp keeps reading a HEAD body until the server closes it.
-- Close probe sockets outside their own read task, as OpmlClient does.
--- Closes redirect probe sockets from a separate one-shot timer each.
---
--- Closing outside the socket's own read task avoids stock SocketHttp
--- blocking on a HEAD body; close errors are ignored.
---
---@param sockets table[]|nil SocketHttp instances to close.
local function closeProbeSockets(sockets)
	for _, socket in pairs(sockets or {}) do
		local timer
		timer = Timer(1, function()
			timer:stop()
			pcall(function()
				socket:close()
			end)
		end, true)
		timer:start()
	end
end

--- Starts the 5-minute power keepalive timer unless it is running.
function StreamPlayer:_startPowerKeepalive()
	if self.powerKeepaliveTimer then
		return
	end

	self.powerKeepaliveTimer = Timer(POWER_KEEPALIVE_INTERVAL, function()
		self:_powerKeepaliveTick()
	end)
	self.powerKeepaliveTimer:start()
end

--- Keeps the Radio's power manager awake during standalone playback.
---
--- Calls Framework.wakeup() while a stream is actively playing so the
--- speaker endpoint is not switched off.
---
---@return boolean|nil blocked False when ownership forbids starting;
---  nil otherwise.
function StreamPlayer:_powerKeepaliveTick()
	if self:_standbyFence() then
		return
	end
	if self.ownership and not self.ownership:canStart() then
		return false
	end
	if not self.playbackActive or self.intentionalStop then
		return
	end

	-- Standalone playback bypasses normal player-mode updates. Keep the native
	-- Radio power manager awake so it does not switch the speaker endpoint off.
	Framework.wakeup()
end

--- Starts the 30-second stall watchdog timer unless it is running.
function StreamPlayer:_startWatchdog()
	if self.watchdogTimer then
		return
	end

	self.watchdogTimer = Timer(WATCHDOG_INTERVAL, function()
		self:_watchdogTick()
	end)
	self.watchdogTimer:start()
end

--- Starts the 1-second audio recovery timer unless it is running.
function StreamPlayer:_startAudioRecovery()
	if self.audioRecoveryTimer then
		return
	end

	self.audioRecoveryTimer = Timer(AUDIO_RECOVERY_INTERVAL, function()
		self:_audioRecoveryTick()
	end)
	self.audioRecoveryTimer:start()
end

--- Polls the decoder for underruns, episode errors and position.
---
--- For episodes, stops on decode errors and reports the position (every
--- 5 s of change). After an output underrun, resumes audio locally once
--- the decode buffer exceeds the threshold (once per underrun episode).
---
---@return boolean|nil blocked False when ownership forbids starting;
---  nil otherwise.
function StreamPlayer:_audioRecoveryTick()
	if self:_standbyFence() then
		return
	end
	if self.ownership and not self.ownership:canStart() then
		self:_resetAudioRecovery()
		return false
	end
	if
		not self.playbackActive
		or self.intentionalStop
		or self.paused
		or self.pendingStation
		or self.reconnectTimer
	then
		self:_resetAudioRecovery()
		return
	end

	local okStatus, status = pcall(function()
		return decode:status()
	end)
	if not okStatus or type(status) ~= "table" then
		return
	end

	if self.desiredStation and self.desiredStation.episode then
		if
			status.decodeState
			and status.decodeState & ((1 << 2) | (1 << 3)) ~= 0
		then
			self:stop("FAILED")
			return
		end
		local position = tonumber(status.elapsed)
		if position and position >= 0 then
			position = math.floor(position) -- native decode.status().elapsed is already milliseconds
			self.desiredStation.position_ms = position
			if
				self.callbacks.onPosition
				and (
					not self.lastPosition
					or math.abs(position - self.lastPosition) >= 5000
				)
			then
				self.lastPosition = position
				self.callbacks.onPosition(
					position,
					self.desiredStation,
					self.stationGeneration
				)
			end
		end
	end

	local playback = self.hookedPlayback
	local audioUnderrun = status.audioState & DECODE_UNDERRUN ~= 0
	local outputUnderrun = playback and playback.sentOutputUnderrunEvent
	if not audioUnderrun and not outputUnderrun then
		self:_resetAudioRecovery()
	else
		local threshold = tonumber(playback and playback.decodeThreshold)
			or 2048
		local buffered = tonumber(status.decodeFull) or 0
		if not self.audioUnderrunRecovered and buffered > threshold then
			-- Playback pauses audio after an output underrun and expects LMS to send strm-u.
			-- Its status bit can clear before this timer sees it, but the playback marker
			-- remains set until the native loop observes healthy audio again.
			-- In standalone mode, resume locally once enough stream data has accumulated.
			decode:resumeAudio()
			self.audioUnderrunRecovered = true
			self.log:warn(
				"StandaloneRadio: resumed audio after output underrun"
			)
		end
	end
end

--- Installs hooks when possible and reconnects stalled streams.
---
--- Installs playback hooks once the local player exists. Schedules a
--- reconnect when an active stream has disappeared or its received byte
--- count has not grown for two consecutive polls.
---
---@return boolean|nil blocked False when ownership forbids starting;
---  nil otherwise.
function StreamPlayer:_watchdogTick()
	-- Parameter synchronization is needed even before the first station starts.
	-- Defer hook installation until the firmware has created its local player.
	if not self.hookedPlayback and Player and self._installHooks then
		local player = Player:getLocalPlayer()
		if player and player.playback then
			self:_installHooks(player.playback)
		end
	end
	if self:_standbyFence() then
		return
	end
	if self.ownership and not self.ownership:canStart() then
		return false
	end
	local station = self.desiredStation
	if
		not station
		or self.intentionalStop
		or self.paused
		or self.episodeEOF
		or self.pendingStation
		or self.reconnectTimer
	then
		self:_resetWatchdog()
		return
	end

	local playback = localPlayback()
	if not playback then
		self:_resetWatchdog()
		return
	end

	if self.playbackActive and not playback.stream then
		self.log:warn(
			"StandaloneRadio: watchdog found no active stream; reconnecting ",
			station.id
		)
		self:_resetWatchdog()
		self:_scheduleReconnect(station, self.generation)
		return
	end

	if not self.playbackActive or not playback.stream then
		self:_resetWatchdog()
		return
	end

	local okStatus, status = pcall(function()
		return decode:status()
	end)
	if not okStatus or type(status) ~= "table" then
		self:_resetWatchdog()
		return
	end

	local bytes = tonumber(status.bytesReceivedL)
		or tonumber(status.bytesReceived)
		or 0
	if bytes <= 0 or bytes ~= self.watchdogBytes then
		self.watchdogBytes = bytes
		self.watchdogStalls = 0
		return
	end

	self.watchdogStalls = self.watchdogStalls + 1
	if self.watchdogStalls >= WATCHDOG_STALL_POLLS then
		self.log:warn(
			"StandaloneRadio: watchdog found stalled stream; reconnecting ",
			station.id
		)
		self:_resetWatchdog()
		self:_scheduleReconnect(station, self.generation)
	end
end

--- Stops and clears a pending reconnect timer.
function StreamPlayer:_cancelReconnect()
	if self.reconnectTimer then
		self.reconnectTimer:stop()
		self.reconnectTimer = nil
	end
end

--- Stops the native decoder and stream.
---
--- Uses Playback:stopInternal() flagged as an intentional stop so the
--- disconnect hook does not reconnect; falls back to decode:stop().
function StreamPlayer:_stopPlayback()
	local playback = localPlayback()
	if playback then
		self.intentionalStop = true
		playback:stopInternal()
		self.intentionalStop = false
	else
		decode:stop()
	end
end

--- Parses an ICY metadata block and reports StreamTitle changes.
---
--- An empty title clears the metadata and re-notifies PLAYING. Ignored
--- unless the radio owns an active stream.
---
---@param data string|any Raw ICY metadata from the SlimProto META packet.
function StreamPlayer:_handleMetadata(data)
	if
		not self.ownsPlayback
		or not self.desiredStation
		or not self.playbackActive
		or type(data) ~= "string"
	then
		return
	end

	local title = string.match(data, "StreamTitle='(.-)';")
		or string.match(data, 'StreamTitle="(.-)";')
	if not title then
		return
	end

	title = string.gsub(title, "%z.*", "")
	title = string.gsub(title, "^%s*(.-)%s*$", "%1")
	if title == "" then
		if self.currentMetadata ~= nil then
			self.currentMetadata = nil
			self.callbacks.onMetadata(
				nil,
				self.desiredStation,
				self.stationGeneration
			)
			self:_notifyState(self.desiredStation, "PLAYING", false)
		end
		return
	end

	if title ~= self.currentMetadata then
		self.currentMetadata = title
		self.callbacks.onMetadata(
			title,
			self.desiredStation,
			self.stationGeneration
		)
		self.log:info("StandaloneRadio: StreamTitle=", title)
	end
end

--- Schedules a reconnect with increasing backoff (2 s to 30 s).
---
--- Episodes are stopped as FAILED instead, unless following a redirect.
--- Notifies RECONNECTING; the timer restarts the stream if still current.
---
---@param station table Station to reconnect.
---@param generation integer Generation the reconnect belongs to.
---@param redirect boolean|nil True when following an HTTP redirect.
function StreamPlayer:_scheduleReconnect(station, generation, redirect)
	if self:_standbyFence() then
		return
	end
	if station and station.episode and not redirect then
		self:stop("FAILED")
		return
	end
	if not self:_isCurrent(generation, station) or self.reconnectTimer then
		return
	end

	local delay = reconnectDelays[self.retryIndex]
		or reconnectDelays[#reconnectDelays]
	if self.retryIndex < #reconnectDelays then
		self.retryIndex = self.retryIndex + 1
	end

	self:_notifyState(station, "RECONNECTING", false)
	self.log:warn(
		"StandaloneRadio: reconnecting ",
		station.id,
		" in ",
		tostring(delay),
		"ms"
	)
	self.reconnectTimer = Timer(delay, function()
		self.reconnectTimer = nil
		if self:_isCurrent(generation, station) then
			self:_begin(station, true)
		end
	end, true)
	self.reconnectTimer:start()
end

--- Reacts to the native stream disconnecting.
---
--- Ignores intentional stops, flushes and disconnects of a superseded
--- stream. Episodes drain on clean EOF or stop as FAILED; live streams
--- report CONNECTION_LOST and schedule a reconnect.
---
---@param reason integer|nil Disconnect reason (0 is a clean FIN).
---@param flush boolean|nil True when the disconnect is a flush.
function StreamPlayer:_handleDisconnect(reason, flush)
	-- While a new connection is pending, a disconnect is the previous stream.
	if
		self.intentionalStop
		or flush
		or not reason
		or not self.ownsPlayback
		or not self.desiredStation
		or self.pendingStation
	then
		return
	end
	if self.hlsMetadata then
		self.hlsMetadata:stop()
	end

	local station = self.desiredStation
	if station.episode then
		if reason == 0 then
			self.episodeEOF = true
			return
		end -- FIN: let decoded audio drain
		self.log:warn(
			"StandaloneRadio: episode transfer failed; not restarting from zero"
		)
		self:stop("FAILED")
		return
	end
	if self.httpsProxyStatus and UrlTransport.isHttps(station.url) then
		self.httpsProxyStatus:transportFailed(station.url)
	end
	local generation = self.generation
	self.playbackActive = false
	self.currentMetadata = nil
	self:_resetWatchdog()
	self:_resetAudioRecovery()
	self:_notifyState(station, "CONNECTION_LOST", false)
	self.log:warn("StandaloneRadio: stream disconnected ", tostring(reason))
	self:_scheduleReconnect(station, generation)
end

--- Completes the current redirect probe and closes its sockets.
---
--- Ignored for a superseded probe token. A failed HLS probe yields nil,
--- since HLS cannot fall back to the unprobed URL.
---
---@param token integer Probe token the result belongs to.
---@param station table|nil Station to play, or nil for terminal failure.
---@param callback fun(station: table|nil) Probe completion callback.
---@param failed boolean|nil True when the probe itself failed.
function StreamPlayer:_finishRedirectProbe(token, station, callback, failed)
	if self.redirectProbeToken ~= token then
		return
	end
	closeProbeSockets(self.redirectProbeSockets)
	self.redirectProbeSockets = nil
	self.redirectProbeRequests = nil
	if failed and station and station.hls then
		station = nil
	end
	callback(station)
end

--- Sends a HEAD probe to follow redirects and detect the stream type.
---
--- Follows up to MAX_STREAM_REDIRECTS hops, resolves MIME-typed playlists,
--- validates HLS proxy responses and maps the content type to a codec.
--- Failures fall back to the current station (except HLS).
---
---@param station table Station to probe.
---@param generation integer Player generation the probe belongs to.
---@param redirectCount integer Hops followed so far.
---@param token integer Probe token; superseded probes are ignored.
---@param callback fun(station: table|nil) Called once with the station
---  to play, or nil on terminal failure.
function StreamPlayer:_probeStreamRedirect(
	station,
	generation,
	redirectCount,
	token,
	callback
)
	if self.generation ~= generation or self.redirectProbeToken ~= token then
		return
	end

	local target, targetErr = transportStation(station, self.log)
	if not target then
		self.log:warn(
			"StandaloneRadio: redirect probe transport failed: ",
			tostring(targetErr)
		)
		self:_finishRedirectProbe(token, station, callback, true)
		return
	end
	self.log:info("StandaloneRadio: redirect probe resolving ", target.host)
	self.resolver:resolve(target.host, function(ip, method, resolveErr)
		if
			self.generation ~= generation
			or self.redirectProbeToken ~= token
		then
			return
		end
		if not ip then
			self.log:warn(
				"StandaloneRadio: redirect probe DNS failed; using current URL: ",
				tostring(resolveErr)
			)
			self:_finishRedirectProbe(token, station, callback, true)
			return
		end

		local hopDone = false
		local request
		request = RequestHttp(
			function(body, err)
				if
					hopDone
					or self.generation ~= generation
					or self.redirectProbeToken ~= token
				then
					return
				end
				hopDone = true
				if target.proxied and self.httpsProxyStatus then
					self.httpsProxyStatus:transportFailed(station.url)
				end
				self.log:warn(
					"StandaloneRadio: redirect probe failed; using current URL: ",
					tostring(err)
				)
				self:_finishRedirectProbe(token, station, callback, true)
			end,
			"HEAD",
			target.path,
			{
				headers = {
					["Host"] = target.hostHeader,
					["Connection"] = "close",
					["User-Agent"] = "SqueezePlay StandaloneRadio",
				},
				--- Handles the HEAD probe response headers.
				---
				--- Dispatches on status and content type: playlist,
				--- HLS, redirect, success (codec detection) or
				--- unexpected status.
				---
				---@param headers table Response header table.
				headersSink = function(headers)
					if
						hopDone
						or self.generation ~= generation
						or self.redirectProbeToken ~= token
					then
						return
					end
					hopDone = true
					local status, statusLine = request:t_getResponseStatus()
					local location = responseLocation(headers)
					self.log:info(
						"StandaloneRadio: redirect probe response=",
						tostring(statusLine)
					)

					-- A local HEAD probe determines the actual elementary codec before
					-- the decoder starts. Directory codec hints are not authoritative.
					local contentType
					for name, value in pairs(headers or {}) do
						if string.lower(name) == "content-type" then
							contentType = string.lower(value)
						end
					end
					if
						not station.hls
						and status
						and status >= 200
						and status < 300
						and contentType
						and (contentType:find("mpegurl", 1, true))
					then
						if redirectCount >= MAX_STREAM_REDIRECTS then
							self:_finishRedirectProbe(token, nil, callback)
							return
						end
						self.playlistResolver = self.playlistResolver
							or OpmlClient.new({
								log = self.log,
								httpsProxyStatus = self.httpsProxyStatus,
							})
						self.playlistResolver:resolveStation(
							station,
							function(resolved, err)
								if
									self.generation ~= generation
									or self.redirectProbeToken ~= token
								then
									return
								end
								if
									not resolved
									or (
										resolved.url == station.url
										and not resolved.hls
									)
								then
									self.log:warn(
										"StandaloneRadio: MIME playlist resolution failed: ",
										tostring(err)
									)
									self:_finishRedirectProbe(
										token,
										nil,
										callback
									)
									return
								end
								self:_probeStreamRedirect(
									resolved,
									generation,
									redirectCount + 1,
									token,
									callback
								)
							end,
							true
						)
						return
					end
					if station.hls then
						if
							not status
							or status < 200
							or status >= 300
							or (
								contentType ~= "audio/aac"
								and contentType ~= "audio/mpeg"
							)
						then
							self.log:warn(
								"StandaloneRadio: native HLS probe failed/unsupported status=",
								tostring(status)
							)
							for name, value in pairs(headers or {}) do
								if string.lower(name) == "x-sb-hls-error" then
									self.log:warn(
										"StandaloneRadio: HLS: ",
										tostring(value)
									)
								end
							end
							self:_finishRedirectProbe(token, nil, callback)
							return
						end
						local copy = {}
						for key, value in pairs(station) do
							copy[key] = value
						end
						copy.codec = contentType == "audio/aac" and "aac"
							or "mp3"
						self:_finishRedirectProbe(token, copy, callback)
						return
					end

					if status and status >= 300 and status < 400 then
						self.log:info(
							"StandaloneRadio: redirect probe Location=",
							UrlTransport.redact(location)
						)
						if
							not location
							or redirectCount >= MAX_STREAM_REDIRECTS
						then
							self.log:warn(
								"StandaloneRadio: redirect probe has no usable Location"
							)
							self:_finishRedirectProbe(
								token,
								station,
								callback,
								true
							)
							return
						end
						local redirected = redirectedStation(station, location)
						if not redirected then
							self.log:warn(
								"StandaloneRadio: redirect probe ignored non-HTTP Location"
							)
							self:_finishRedirectProbe(
								token,
								station,
								callback,
								true
							)
							return
						end
						self:_probeStreamRedirect(
							redirected,
							generation,
							redirectCount + 1,
							token,
							callback
						)
						return
					end

					if status and status >= 200 and status < 300 then
						self.log:info(
							"StandaloneRadio: redirect probe final URL=",
							UrlTransport.redact(station.url)
						)
						if station.provider then
							local mime = contentType
								and contentType:match("^[^;]+")
							local codecs = {
								["audio/aac"] = "aac",
								["audio/aacp"] = "aac+",
								["audio/mpeg"] = "mp3",
								["audio/ogg"] = "ogg",
								["application/ogg"] = "ogg",
								["audio/flac"] = "flac",
							}
							if codecs[mime] then
								local copy = {}
								for key, value in pairs(station) do
									copy[key] = value
								end
								copy.codec = codecs[mime]
								station = copy
							end
						end
						self:_finishRedirectProbe(token, station, callback)
						return
					end

					self.log:warn(
						"StandaloneRadio: redirect probe unexpected status; using current URL"
					)
					self:_finishRedirectProbe(token, station, callback, true)
				end,
			}
		)

		-- Firmware 7.7.3 RequestHttp serializes query/params only for GET.
		-- Keep the original encoded request target for this HEAD instance;
		-- do not patch the shared framework or decode signed URL components.
		--- Builds the HEAD request line from the raw encoded path.
		---
		---@return string line "HEAD " plus the path without its fragment.
		request.t_getRequestString = function()
			return "HEAD " .. string.match(target.path, "^[^#]*")
		end

		local socket = SocketHttp(
			jnt,
			ip,
			target.port or 80,
			"StandaloneRadioRedirectProbe"
		)
		self.redirectProbeSockets[#self.redirectProbeSockets + 1] = socket
		self.redirectProbeRequests[#self.redirectProbeRequests + 1] = request
		local ok, fetchErr = pcall(function()
			socket:fetch(request)
		end)
		if not ok and not hopDone then
			hopDone = true
			if target.proxied and self.httpsProxyStatus then
				self.httpsProxyStatus:transportFailed(station.url)
			end
			self.log:warn(
				"StandaloneRadio: redirect probe could not start: ",
				tostring(fetchErr)
			)
			self:_finishRedirectProbe(token, station, callback, true)
		end
	end)
end

--- Starts a fresh redirect probe, superseding any earlier one.
---
--- Cancels a pending playlist resolution and closes old probe sockets.
---
---@param station table Station to probe.
---@param generation integer Player generation the probe belongs to.
---@param callback fun(station: table|nil) Called with the station to play.
function StreamPlayer:_resolveStreamRedirect(station, generation, callback)
	if self.playlistResolver and self.playlistResolver.cancelPlaylist then
		self.playlistResolver:cancelPlaylist()
	end
	self.redirectProbeToken = (self.redirectProbeToken or 0) + 1
	local token = self.redirectProbeToken
	closeProbeSockets(self.redirectProbeSockets)
	self.redirectProbeSockets = {}
	self.redirectProbeRequests = {}
	self:_probeStreamRedirect(station, generation, 0, token, callback)
end

-- Metadata is bound to the decoder generation and audio-consumption clock.
--- Starts timed metadata polling for an HLS proxy session.
---
---@param session string|nil HLS session id from X-SB-HLS-Session.
function StreamPlayer:_startHlsMetadata(session)
	if not session then
		return
	end
	self.hlsMetadata = self.hlsMetadata
		or HlsMetadata.new({
			log = self.log,
			--- Checks whether HLS metadata for a generation is still wanted.
			---
			---@param generation integer Decoder generation of the metadata.
			---@return any current Truthy while that generation's
			---  HLS station plays.
			current = function(generation)
				return generation == self.generation
					and self.ownsPlayback
					and self.desiredStation
					and self.desiredStation.hls
					and not self.intentionalStop
			end,
			--- Reads the decoder's elapsed playback time.
			---
			---@return number|nil elapsed Elapsed milliseconds, or
			---  nil if unknown.
			position = function()
				local ok, status = pcall(function()
					return decode:status()
				end)
				return ok
						and type(status) == "table"
						and tonumber(status.elapsed)
					or nil
			end,
			--- Forwards a timed metadata event for the current generation.
			---
			---@param event table Timed metadata event.
			---@param generation integer Decoder generation of the event.
			update = function(event, generation)
				if
					generation == self.generation
					and self.callbacks.onTimedMetadata
				then
					self.callbacks.onTimedMetadata(
						event,
						self.desiredStation,
						self.stationGeneration
					)
				end
			end,
		})
	self.hlsMetadata:start(session, self.generation)
end

--- Hooks the native player and Playback for standalone streaming.
---
--- Wraps power off, parameter refresh, the source chooser handoff (legacy
--- mode only), gain, strm/cont/aude, response headers, SlimProto send and
--- stream disconnect. With ownership, originals are recorded for later
--- restore; a recording failure raises an error.
---
---@param playback table Native Playback instance to hook.
---@return boolean|nil blocked False when ownership forbids starting;
---  nil otherwise.
function StreamPlayer:_installHooks(playback)
	if self.ownership and not self.ownership:canStart() then
		return false
	end
	if self.hookedPlayback == playback then
		return
	end

	-- LocalPlayer:setPower(false) only pauses the native decoder. Stop our
	-- independently managed stream first, so recovery cannot unpause/reconnect
	-- it behind the powered-off clock. Preserve the stock power transition.
	local player = Player:getLocalPlayer()
	if
		player
		and player.playback == playback
		and type(player.setPower) == "function"
	then
		local originalPower = player.setPower
		local powerEpoch = self.ownership and self.ownership.epoch
		--- Stops standalone playback before the stock power-off transition.
		---
		---@param instance table LocalPlayer instance.
		---@param on boolean New power state.
		---@param ... any Extra arguments for the original setPower.
		---@return any result Result of the original setPower.
		player.setPower = function(instance, on, ...)
			if
				not on
				and self.ownsPlayback
				and (
					not self.ownership
					or (
						self.ownership.epoch == powerEpoch
						and self.ownership:canStart()
					)
				)
			then
				self.log:info(
					"StandaloneRadio: power off stops standalone playback"
				)
				self:stop()
			end
			return originalPower(instance, on, ...)
		end
		if
			self.ownership
			and not self.ownershipHooks:record(
				player,
				"setPower",
				originalPower
			)
		then
			error("ownership power hook recording failed")
		end
	end

	-- Stock Player refreshes volume/power for every stale sequence snapshot.
	-- Base can publish both intermediate volume and power snapshots, causing
	-- each refresh to advance the sequence again before its echo arrives.
	-- Coalesce identical refreshes briefly on the identified loopback Base only.
	local hasMigration, migration =
		pcall(require, "applets.StandaloneBase.ServerMigration")
	if
		hasMigration
		and player
		and type(player.refreshLocallyMaintainedParameters) == "function"
	then
		local originalRefresh = player.refreshLocallyMaintainedParameters
		local refreshed
		--- Coalesces repeated volume/power refreshes to the loopback Base.
		---
		--- For the local Base server, rebases a stale sequence number and skips
		--- an identical refresh within 2 s; other servers pass through.
		---
		---@param instance table Player instance.
		---@param ... any Arguments for the original refresh.
		---@return any result Result of the original refresh (non-Base only).
		player.refreshLocallyMaintainedParameters = function(instance, ...)
			local server = instance:getSlimServer()
			local address = server and server:getIpPort()
			if
				server
				and server.id == migration.LOCAL_UUID
				and (
					address == "localhost"
					or (
						type(address) == "string"
						and string.match(address, "^127%.")
					)
				)
			then
				local now = Framework:getTicks()
				local sequence = instance:getCurrentSequenceNumber()
				-- Base survives a SqueezePlay restart; the firmware counter does not.
				-- Rebase this loopback controller before publishing its local values,
				-- rather than incrementing thousands of rejected stale commands.
				local serverSequence = instance.state
					and tonumber(instance.state.seq_no)
				if
					serverSequence
					and serverSequence > sequence
					and instance.playback
					and type(instance.playback.sequenceNumber) == "number"
				then
					instance.playback.sequenceNumber = serverSequence
					sequence = instance:getCurrentSequenceNumber()
				end
				local volume = instance:getVolume()
				local power = jiveMain:getSoftPowerState()
				if
					refreshed
					and refreshed.server == server
					and refreshed.sequence == sequence
					and refreshed.volume == volume
					and refreshed.power == power
					and now >= refreshed.at
					and now - refreshed.at < 2000
				then
					return
				end
				originalRefresh(instance, ...)
				refreshed = {
					server = server,
					sequence = instance:getCurrentSequenceNumber(),
					volume = volume,
					power = power,
					at = now,
				}
				return
			end
			refreshed = nil
			return originalRefresh(instance, ...)
		end
		if
			self.ownership
			and not self.ownershipHooks:record(
				player,
				"refreshLocallyMaintainedParameters",
				originalRefresh
			)
		then
			error("ownership parameter sync hook recording failed")
		end
	end

	if not self.ownership then
		-- Connection control is not user intent. Only the source chooser's committed
		-- transition may release this decoder; background connect/updateInit/HELO
		-- paths never enter this method. Keep this guard on the actual local player.
		--- Releases radio playback when the user selects a remote library.
		---
		--- Ignored for other players and loopback servers. Cancels pending
		--- resolution, stops owned playback and fires onHandoff.
		---
		---@param player table|nil Player being connected.
		---@param server table|nil SlimServer being selected.
		local function handoff(player, server)
			if not player or player.playback ~= playback or not server then
				return
			end
			local address = server:getIpPort()
			if type(address) ~= "string" or address == "" then
				return
			end
			if
				address == "localhost"
				or (
					type(address) == "string"
					and string.match(address, "^127%.")
				)
			then
				return
			end
			if self.callbacks.onCancelPending then
				self.callbacks.onCancelPending()
			end
			if not self.ownsPlayback then
				self.resumeAfterStop = false
				return
			end
			self.log:info(
				"StandaloneRadio: releasing playback for explicit library selection"
			)
			self:stop()
			self.resumeAfterStop = false
			self.desiredStation = nil
			if self.callbacks.onHandoff then
				self.callbacks.onHandoff()
			end
		end
		--- Wraps ChooseMusicSource connect/select so they trigger the handoff.
		---
		--- Idempotent per chooser and stream player.
		---
		---@param chooser table|any ChooseMusicSource applet (or module).
		---@return boolean patched True when the chooser is (already) patched.
		local function patchChooser(chooser)
			if
				type(chooser) ~= "table"
				or type(chooser._doConnectPlayer) ~= "function"
			then
				return false
			end
			if
				chooser._standaloneRadioHandoff == chooser._doConnectPlayer
				and chooser._standaloneRadioHandoffOwner == self
			then
				return true
			end
			local originalConnect = chooser._doConnectPlayer
			--- Runs the radio handoff, then the stock connect.
			---
			---@param instance table Chooser instance.
			---@param player table Player to connect.
			---@param server table Server to connect to.
			---@param ... any Extra arguments for the original.
			---@return any result Result of the original _doConnectPlayer.
			chooser._doConnectPlayer = function(instance, player, server, ...)
				handoff(player, server)
				return originalConnect(instance, player, server, ...)
			end
			-- Selecting the already-connected library returns before _doConnectPlayer.
			local originalSelect = chooser.selectServer
			if type(originalSelect) == "function" then
				--- Runs the handoff when re-selecting the connected
				--- library.
				---
				---@param instance table Chooser instance.
				---@param server table Selected server.
				---@param ... any Extra arguments for the original.
				---@return any result Result of the original selectServer.
				chooser.selectServer = function(instance, server, ...)
					local player = Player:getLocalPlayer()
					if
						player
						and player:getSlimServer() == server
						and player:isConnected()
						and not instance.ignoreServerConnected
						and not server:isPasswordProtected()
						and (not server:getVersion() or server:isCompatible())
					then
						handoff(player, server)
					end
					return originalSelect(instance, server, ...)
				end
			end
			chooser._standaloneRadioHandoff = chooser._doConnectPlayer
			chooser._standaloneRadioHandoffOwner = self
			return true
		end
		-- AppletManager executes loadfile and can replace methods loaded by require.
		-- Its managed instance (including every reopen after free) must be patched.
		local manager = appletManager
		local ok, patched
		if manager and type(manager.loadApplet) == "function" then
			manager._standaloneRadioPatchChooser = patchChooser
			if manager._standaloneRadioChooserLoader ~= manager.loadApplet then
				local originalLoad = manager.loadApplet
				--- Loads an applet; patches ChooseMusicSource on load.
				---
				---@param instance table AppletManager.
				---@param name string Applet name.
				---@param ... any Extra arguments for the original loadApplet.
				---@return table|nil applet The loaded applet.
				local wrapped = function(instance, name, ...)
					local applet = originalLoad(instance, name, ...)
					if name == "ChooseMusicSource" then
						instance._standaloneRadioPatchChooser(applet)
					end
					return applet
				end
				manager.loadApplet = wrapped
				manager._standaloneRadioChooserLoader = wrapped
			end
			ok, patched = pcall(function()
				return patchChooser(manager:loadApplet("ChooseMusicSource"))
			end)
		else
			-- Standalone fixtures and alternative Jive loaders without AppletManager.
			ok, patched = pcall(function()
				return patchChooser(
					require("applets.ChooseMusicSource.ChooseMusicSourceApplet")
				)
			end)
		end
		if not ok or not patched then
			self.log:warn(
				"StandaloneRadio: source chooser unavailable; automatic handoff disabled"
			)
		end
	end

	local ownershipEpoch = self.ownership and self.ownership.epoch
	--- Checks whether these hooks belong to a revoked ownership epoch.
	---
	---@return boolean|nil retired True when ownership changed or no longer
	---  allows starting; nil/false without ownership.
	local function retiredOwnershipHook()
		return self.ownership
			and (
				self.ownership.epoch ~= ownershipEpoch
				or not self.ownership:canStart()
			)
	end
	local ownershipOriginals = {}
	if self.ownership then
		for _, key in pairs({
			"_audg",
			"_strm",
			"_cont",
			"_aude",
			"_streamHttpHeaders",
			"_streamDisconnect",
		}) do
			ownershipOriginals[key] = playback[key]
		end
		ownershipOriginals.send = playback.slimproto.send
	end
	-- Playback subscriptions call these methods dynamically. Do not replace the
	-- SlimProto transport or reconnect machinery. isLocal is how stock setVolume
	-- distinguishes physical/controller gain updates from wire audg commands.
	local originalGain = playback._audg
	if originalGain then
		--- Drops server gain commands while the radio owns playback.
		---
		--- Local (physical/controller) gain changes always pass through.
		---
		---@param instance table Playback instance.
		---@param data table audg command data.
		---@param isLocal boolean|nil True for local volume changes.
		---@return any result Result of the original handler, if forwarded.
		playback._audg = function(instance, data, isLocal)
			if retiredOwnershipHook() then
				return
			end
			if self.ownsPlayback and not isLocal then
				return
			end
			return originalGain(instance, data, isLocal)
		end
	end
	for _, name in pairs({ "_strm", "_cont", "_aude" }) do
		local original = playback[name]
		if original then
			--- Drops server strm/cont/aude while the radio owns
			--- playback.
			---
			--- A forwarded strm "s" (server start) clears resume-after-stop.
			---
			---@param instance table Playback instance.
			---@param ... any Command arguments.
			---@return any result Result of the original handler, if forwarded.
			playback[name] = function(instance, ...)
				if retiredOwnershipHook() then
					return
				end
				if self.ownsPlayback then
					return
				end
				if name == "_strm" then
					local data = ...
					if type(data) == "table" and data.command == "s" then
						self.resumeAfterStop = false
					end
				end
				return original(instance, ...)
			end
		end
	end

	local originalHeaders = playback._streamHttpHeaders
	--- Inspects the radio stream's response headers after stock handling.
	---
	--- Records observed codec and bitrate, traces headers, starts HLS
	--- metadata, follows redirects, sets the ICY metadata interval and
	--- reports PLAYING/onConnected, or retries on an error status.
	---
	---@param instance table Playback instance.
	---@param headers string|any Raw response header text.
	playback._streamHttpHeaders = function(instance, headers)
		if retiredOwnershipHook() then
			return
		end
		-- Let the native player parse and accept the response before our
		-- diagnostic/redirect handling examines it.
		originalHeaders(instance, headers)
		-- Native LMS/Base streams, including their redirects, are not Radio's.
		if not (self.ownsPlayback and self.desiredStation) then
			return
		end
		local headerText = type(headers) == "string" and headers
			or tostring(headers)
		local statusLine = string.match(headerText, "^([^\r\n]+)")
		local status =
			tonumber(string.match(statusLine or "", "^HTTP/%d%.%d%s+(%d%d%d)"))
		if
			self.desiredStation
			and (status == 200 or string.match(statusLine or "", "^ICY%s+200"))
		then
			local lower = string.lower(headerText)
			local contentType =
				string.match(lower, "\ncontent%-type:%s*([^;%s\r\n]+)")
			local codecs = {
				["audio/mpeg"] = "mp3",
				["audio/mp3"] = "mp3",
				["audio/aac"] = "aac",
				["audio/aacp"] = "aac",
				["audio/flac"] = "flc",
				["audio/x-flac"] = "flc",
				["audio/ogg"] = "ogg",
			}
			local bitrate = tonumber(string.match(lower, "\nicy%-br:%s*(%d+)"))
			self.desiredStation.observedAudio = {
				codec = codecs[contentType],
				bitrate_kbps = bitrate
						and bitrate > 0
						and bitrate <= 100000
						and bitrate
					or nil,
			}
		end
		if self.streamTrace then
			local values = {}
			for name, value in
				headerText:gmatch("\r?\n([^:\r\n]+):%s*([^\r\n]*)")
			do
				values[name] = value
			end
			self.streamTrace:headers(
				status or tonumber((statusLine or ""):match("^ICY%s+(%d+)")),
				values
			)
		end
		if
			self.desiredStation
			and self.desiredStation.hls
			and status == 200
		then
			local session = string.match(
				string.lower(headerText),
				"x%-sb%-hls%-session:%s*([0-9a-f]+)"
			)
			self:_startHlsMetadata(session)
		end
		self.log:info("StandaloneRadio: stream response=", tostring(statusLine))
		if
			self.desiredStation
			and self.desiredStation.episode
			and status
			and status >= 400
		then
			self:stop("FAILED")
			return
		end
		local location = string.match(headerText, "[Ll]ocation:%s*([^\r\n]+)")
		if status and status >= 300 and status < 400 and location then
			self.log:info(
				"StandaloneRadio: stream redirect location=",
				UrlTransport.redact(location)
			)
			if self.redirectCount >= MAX_STREAM_REDIRECTS then
				self.log:warn("StandaloneRadio: too many stream redirects")
				return
			end
			local redirected = redirectedStation(self.desiredStation, location)
			if not redirected then
				self.log:warn(
					"StandaloneRadio: ignoring non-HTTP stream redirect"
				)
				return
			end
			self.redirectCount = self.redirectCount + 1
			self.desiredStation = redirected
			self.retryIndex = 1
			self:_scheduleReconnect(redirected, self.generation, true)
			return
		elseif status and status >= 200 and status < 300 then
			self.redirectCount = 0
		end
		local interval = tonumber(
			string.match(string.lower(headerText), "icy%-metaint:%s*(%d+)")
		)
		if interval and interval > 0 then
			Stream:icyMetaInterval(interval)
			self.log:info("StandaloneRadio: icy-metaint=", tostring(interval))
		end

		if self.desiredStation and not self.intentionalStop then
			if self:_standbyFence() then
				return
			end
			-- An error response is not audio: keep the backoff, do not report PLAYING.
			local icyStatus = string.match(statusLine or "", "^ICY%s+(%d+)")
			if
				(status and status >= 300)
				or (not status and icyStatus and icyStatus ~= "200")
			then
				self.log:warn(
					"StandaloneRadio: stream request failed; retrying"
				)
				self:_scheduleReconnect(self.desiredStation, self.generation)
				return
			end
			self.playbackActive = true
			self:_powerKeepaliveTick()
			self.retryIndex = 1
			self:_notifyState(self.desiredStation, "PLAYING", false)
			self.callbacks.onConnected(
				self.desiredStation,
				self.stationGeneration
			)
		end
	end

	local slimproto = playback.slimproto
	local originalSend = slimproto.send
	--- Filters SlimProto packets while the radio owns playback.
	---
	--- HELO and STAT always pass; META feeds ICY metadata; episode STMu/STMn
	--- stop playback; other packets are suppressed while owned.
	---
	---@param proto table SlimProto instance.
	---@param packet table|any Outgoing packet.
	---@param force boolean|nil Force flag for the original send.
	---@return any result True when suppressed, else the original result.
	slimproto.send = function(proto, packet, force)
		if retiredOwnershipHook() then
			return
		end
		local opcode = type(packet) == "table" and packet.opcode or nil
		if
			self.hookedPlayback == playback
			and self.ownsPlayback
			and self.playbackActive
			and not self.paused
			and not self.intentionalStop
			and opcode == "STAT"
			and packet.event == "STMo"
			and not playback.sentOutputUnderrunEvent
		then
			-- Stock Playback auto-pauses, sends STMo, then sets this marker.
			-- A fresh auto-pause rearms recovery even if our timer missed the
			-- healthy interval. _reconnect resends STMo with the marker set;
			-- that is still the same episode and must not rearm the latch.
			self:_resetAudioRecovery()
		end
		-- HELO is connection control, not standalone stream metadata. Suppressing
		-- it makes both local sbbase and an external LMS time out the connection.
		if opcode == "HELO" then
			return originalSend(proto, packet, force)
		end
		if
			self.ownsPlayback
			and self.desiredStation
			and self.desiredStation.episode
			and opcode == "STAT"
		then
			if packet.event == "STMu" then
				self:stop()
				return true
			end -- audio drained, not merely network EOF
			if packet.event == "STMn" then
				self:stop("FAILED")
				return true
			end
		end
		if type(packet) == "table" and packet.opcode == "META" then
			self:_handleMetadata(packet.data)
		end
		-- Keep the loopback LMS session alive while standalone audio owns the
		-- decoder. STAT carries both the periodic SlimProto heartbeat and benign
		-- playback state updates; StandaloneBase consumes these locally. Other
		-- packets remain suppressed so an unrelated LMS cannot control this
		-- independently managed stream.
		if
			self.ownsPlayback
			and not (type(packet) == "table" and packet.opcode == "STAT")
		then
			return true
		end
		return originalSend(proto, packet, force)
	end

	local originalDisconnect = playback._streamDisconnect
	--- Runs the stock disconnect, then the radio's reconnect handling.
	---
	--- Retired hooks forward only during ownership cleanup.
	---
	---@param instance table Playback instance.
	---@param reason integer|nil Disconnect reason.
	---@param flush boolean|nil True for a flush.
	---@return any result Original result during ownership cleanup only.
	playback._streamDisconnect = function(instance, reason, flush)
		if retiredOwnershipHook() then
			if self.ownershipCleaning then
				return originalDisconnect(instance, reason, flush)
			end
			return
		end
		if self.streamTrace then
			self.streamTrace:finish(
				tostring(reason or "disconnected"),
				"unknown"
			)
		end
		originalDisconnect(instance, reason, flush)
		self:_handleDisconnect(reason, flush)
	end

	if self.ownership then
		for key, original in pairs(ownershipOriginals) do
			local target = key == "send" and playback.slimproto or playback
			if not self.ownershipHooks:record(target, key, original) then
				error("ownership hook recording failed")
			end
		end
	end
	self.hookedPlayback = playback
	self.log:info("StandaloneRadio: ICY and disconnect hooks installed")
end

--- Starts (or restarts) streaming a station on the local decoder.
---
--- Takes playback ownership, bumps generations, probes redirects, then in
--- a Task resolves the host, configures Playback and starts the decoder
--- and stream connection. A fresh start fires onSelected and selects the
--- local player; failures stop as FAILED or schedule a reconnect.
---
---@param station table Station to play.
---@param reconnect boolean True for a reconnect of the same selection.
---@return boolean|nil started True when started; false when blocked by
---  ownership or no playback; nil in standby.
function StreamPlayer:_begin(station, reconnect)
	if self:_standbyFence() then
		return
	end
	if self.ownership and not self.ownership:canStart() then
		return false
	end
	self.paused = false
	self.episodeEOF = false
	self.lastPosition = nil
	if station.episode then
		station.position_ms = 0
	end
	if self.hlsMetadata then
		self.hlsMetadata:stop()
	end
	self:_cancelReconnect()
	self.ownsPlayback = true
	self.resumeAfterStop = false
	self.generation = self.generation + 1
	local generation = self.generation
	self.desiredStation = station
	station.observedAudio = nil
	self.redirectCount = self.redirectCount or 0
	self.pendingStation = station
	self.currentMetadata = nil
	self.playbackActive = false
	self:_resetWatchdog()
	self:_resetAudioRecovery()
	if not reconnect then
		self.stationGeneration = self.stationGeneration + 1
		self.retryIndex = 1
		self.redirectCount = 0
		self.lastStation = station
		self.callbacks.onSelected(station, self.stationGeneration)
	end

	local playback, player, err = localPlayback()
	if not playback then
		self.ownsPlayback = false
		self.pendingStation = nil
		self:_notifyState(station, "FAILED", true)
		self.log:warn("StandaloneRadio: ", err)
		return false
	end
	-- Audio is always started on this Radio's local decoder. Keep the UI's
	-- library chooser on that same player instead of a remembered remote/orphan
	-- player. Background stream recovery must not change a user's selection.
	if not reconnect and Player:getCurrentPlayer() ~= player then
		self.log:info("StandaloneRadio: selecting the local playback owner")
		Player:setCurrentPlayer(player)
	end
	self:_installHooks(playback)
	-- Do not disconnect SlimProto here. StandaloneBase is a loopback-only LMS;
	-- retaining its session preserves the current player identity and lets the
	-- stock Home/Now Playing UI continue to receive server state.
	self:_notifyState(station, "RESOLVING", true)

	self:_resolveStreamRedirect(station, generation, function(playStation)
		if self.generation ~= generation then
			return
		end
		if not playStation then
			-- Terminal failure: release ownership and the previous stream.
			self:stop("FAILED")
			return
		end
		self.desiredStation = playStation
		self.pendingStation = playStation
		Task("StandaloneRadioPlay", self, function()
			local networkStation, transportErr =
				transportStation(playStation, self.log)
			if not networkStation then
				if not self:_isCurrent(generation, playStation) then
					return
				end
				self.log:warn(
					"StandaloneRadio: playback transport failed: ",
					tostring(transportErr)
				)
				self:stop("FAILED")
				return
			end
			self.log:info("StandaloneRadio: selected ", playStation.id)
			self.log:info(
				"StandaloneRadio: resolving playback host ",
				networkStation.host
			)
			local trace = UrlTransport.beginTrace
				and UrlTransport.beginTrace(
					"radio-stream:" .. tostring(playStation.id),
					playStation.url
				)
			self.resolver:resolve(networkStation.host, function(ip)
				if not self:_isCurrent(generation, playStation) then
					if trace then
						trace:finish("cancelled", "unknown")
					end
					return
				end
				if not ip then
					if trace then
						trace:finish(
							"DNS failed: " .. networkStation.host,
							"unknown"
						)
					end
					if not reconnect then
						self:stop("FAILED")
						return
					end
					self.pendingStation = nil
					self:_notifyState(playStation, "FAILED", false)
					self:_scheduleReconnect(playStation, generation)
					return
				end

				self:_notifyState(playStation, "CONNECTING", false)
				self.intentionalStop = true
				playback:stopInternal()
				self.intentionalStop = false
				self.streamTrace = trace
				player:incrementSequenceNumber()

				local decoder = decoderFor(playStation)
				playback.flags = 0
				playback.mode = decoder.mode
				playback.header = "GET "
					.. networkStation.path
					.. " HTTP/1.0\r\n"
					.. "Host: "
					.. networkStation.hostHeader
					.. "\r\n"
					.. "User-Agent: SqueezePlay StandaloneRadio\r\n"
					.. (trace and ("X-SB-Trace-Id: " .. trace.id .. "\r\n") or "")
					.. "Icy-MetaData: 1\r\n"
					.. "Accept: "
					.. decoder.accept
					.. "\r\n"
					.. (playStation.hls and ("X-SB-HLS-Codec: " .. (decoder.mode == "a" and "aac" or "mp3") .. "\r\n") or "")
					.. "Cache-Control: no-cache\r\n\r\n"
				playback.autostart = "1"
				playback.threshold = 0
				playback.sentResume = false
				playback.sentResumeDecoder = false
				playback.sentDecoderFullEvent = false
				playback.sentOutputUnderrunEvent = false
				playback.sentAudioUnderrunEvent = false
				playback.isLooping = false
				playback.ignoreStream = false
				playback.decodeThreshold = 2048
				Stream:icyMetaInterval(0)

				decode:start(
					string.byte(decoder.mode),
					0,
					0,
					0,
					0,
					0,
					0,
					string.byte(decoder.sampleSize or "0"),
					string.byte(decoder.sampleRate or "0"),
					string.byte(decoder.channels or "0"),
					string.byte(decoder.endianness or "0")
				)
				self.pendingStation = nil
				self.log:info(
					"StandaloneRadio: decoder started codec=",
					tostring(playStation.codec),
					" mode=",
					decoder.mode
				)
				playback:_streamConnect(ip, networkStation.port)
			end)
		end):addTask()
	end)
	return true
end

--- Starts a new station selection.
---
---@param station table Station to play.
---@return boolean|nil started See StreamPlayer:_begin.
function StreamPlayer:start(station)
	return self:_begin(station, false)
end

--- Stops radio playback and releases decoder ownership.
---
--- Invalidates pending callbacks, cancels resolution, probes and
--- reconnects, stops the decoder and notifies the final state. A plain
--- stop allows a later Play to resume.
---
---@param state string|nil Final state to report (default "STOPPED").
---@return boolean|nil blocked False when ownership forbids it; nil
---  otherwise.
function StreamPlayer:stop(state)
	if
		self.ownership
		and not self.ownershipCleaning
		and not self.ownership:canStart()
	then
		return false
	end
	-- A stopped Radio may resume while awake, until another source takes over.
	if self.ownsPlayback then
		self.resumeAfterStop = state == nil or state == "STOPPED"
	end
	-- Invalidate in-flight callbacks before cancellation can call them back.
	self.generation = self.generation + 1
	self.desiredStation = nil
	self.paused = false
	self.episodeEOF = false
	self.lastPosition = nil
	if self.hlsMetadata then
		self.hlsMetadata:stop()
	end
	if self.playlistResolver and self.playlistResolver.cancelPlaylist then
		self.playlistResolver:cancelPlaylist()
	end
	if self.redirectProbeSockets then
		closeProbeSockets(self.redirectProbeSockets)
		self.redirectProbeSockets = nil
	end
	self.ownsPlayback = false
	self:_cancelReconnect()
	self.pendingStation = nil
	self.currentMetadata = nil
	self.playbackActive = false
	self:_resetWatchdog()
	self:_resetAudioRecovery()
	self:_stopPlayback()
	if self.lastStation then
		self:_notifyState(self.lastStation, state or "STOPPED", false)
	end
	self.log:info("StandaloneRadio: stopped")
end

--- Cancels a pending connection (Back while connecting).
---
---@return boolean cancelled True when a pending connection was stopped;
---  false while playing or when nothing is pending.
function StreamPlayer:stopConnecting()
	if self.playbackActive then
		self.log:info("StandaloneRadio: back ignored; stream is playing")
		return false
	end
	if
		not self.desiredStation
		and not self.pendingStation
		and not self.reconnectTimer
	then
		return false
	end

	self.log:info("StandaloneRadio: back cancels pending connection")
	self:stop()
	return true
end

--- Pauses an episode or stops a live stream.
---
---@return boolean|nil result False when ownership forbids it; otherwise
---  the result of stop() for live streams, or nil.
function StreamPlayer:pause()
	if self.ownership and not self.ownership:canStart() then
		return false
	end
	if not self.desiredStation or not self.desiredStation.episode then
		return self:stop()
	end
	if not self.playbackActive or self.paused then
		return
	end
	self.paused = true
	self:_resetAudioRecovery()
	decode:pauseAudio(0)
	self:_notifyState(self.desiredStation, "PAUSED", false)
end

--- Resumes a paused episode or (re)starts the last station.
---
--- A no-op while already playing or connecting.
---
---@return boolean|nil started True when playing/started, false when
---  blocked or nothing to play; nil when start() is skipped in standby.
function StreamPlayer:play()
	if self.ownership and not self.ownership:canStart() then
		return false
	end
	if self.paused and self.desiredStation and self.desiredStation.episode then
		self.paused = false
		decode:resumeAudio()
		self.audioUnderrunRecovered = true
		-- Explicit Play already resumed this episode; a stale marker must not
		-- trigger a second resume before healthy audio or a new auto-pause.
		self:_notifyState(self.desiredStation, "PLAYING", false)
		return true
	end
	-- Like stock "mode play", Play while playing or connecting is a no-op.
	if self.desiredStation and (self.playbackActive or self.pendingStation) then
		return true
	end
	local station = self.lastStation or self.desiredStation
	if station then
		return self:start(station)
	end
	return false
end

-- lastStation is the user's selection; desiredStation may be a transient
-- redirected or playlist-resolved transport copy.
--- Returns the user's selected station.
---
---@return table|nil station lastStation, else the transient desired copy.
function StreamPlayer:getCurrentStation()
	return self.lastStation or self.desiredStation
end

--- Reports whether a stream is actively playing (not paused).
---
---@return boolean|nil playing True while audio is playing.
function StreamPlayer:isPlaying()
	return self.playbackActive and not self.paused
end

-- Manual opt-in only; attach before this instance installs any legacy hooks.
--- Attaches an ownership gate before any hooks are installed.
---
---@param gate table OwnershipBinding instance.
---@return boolean ok False when already configured, hooked or playing.
function StreamPlayer:configureOwnership(gate)
	if self.ownership or self.hookedPlayback or self.ownsPlayback then
		return false
	end
	self.ownership = gate
	self.ownershipHooks = require("applets.StandaloneBase.OwnershipHooks").new()
	return true
end
--- Stops all radio activity before ownership is revoked.
---
--- Bumps the generation, remembers the station, stops the background
--- timers and stops playback or cancels pending work.
---
---@return boolean ok True when cleanup raised no error.
function StreamPlayer:ownershipFence()
	local wasOwned = self.ownsPlayback
	self.generation = self.generation + 1
	self.ownershipStation = self.desiredStation or self.lastStation
	self.desiredStation = nil
	for _, key in pairs({
		"watchdogTimer",
		"audioRecoveryTimer",
		"powerKeepaliveTimer",
	}) do
		if self[key] then
			self[key]:stop()
			self[key] = nil
		end
	end
	self.ownershipCleaning = true
	local ok = pcall(function()
		if wasOwned then
			self:stop()
		else
			self:_cancelReconnect()
			self.pendingStation = nil
			self.playbackActive = false
			if self.hlsMetadata then
				self.hlsMetadata:stop()
			end
			if
				self.playlistResolver and self.playlistResolver.cancelPlaylist
			then
				self.playlistResolver:cancelPlaylist()
			end
		end
	end)
	self.ownershipCleaning = false
	return ok
end
--- Restores all recorded native hooks.
---
---@return boolean ok True when restored (hooks may be reinstalled later).
function StreamPlayer:ownershipReleaseHooks()
	if not self.ownershipHooks:restore() then
		return false
	end
	self.hookedPlayback = nil
	self.ownershipHooks = require("applets.StandaloneBase.OwnershipHooks").new()
	return true
end
--- Resumes background timers after ownership is granted.
---
--- Keeps the remembered selection without restarting playback.
function StreamPlayer:ownershipGranted()
	self:_startWatchdog()
	self:_startAudioRecovery()
	self:_startPowerKeepalive()
	-- Retain selection; restarting remains a fresh user play action.
	self.lastStation = self.ownershipStation or self.lastStation
	self.desiredStation = nil
end

--- Creates the radio's ownership binding from runtime options.
---
---@param options table|nil Options normalized by OwnershipRuntime.options.
---@return table|nil binding RadioOwnership binding, or nil when
---  ownership is disabled or unavailable.
function StreamPlayer:createOwnership(options)
	options =
		require("applets.StandaloneBase.OwnershipRuntime").options(options)
	if not options then
		return nil
	end
	options.player = self
	return require("applets.StandaloneRadio.RadioOwnership").new(options)
end
