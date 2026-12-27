local pcall, setmetatable, tostring, tonumber =
	pcall, setmetatable, tostring, tonumber

module(...)

local Navigation = {}
Navigation.__index = Navigation
local RETRY_DELAYS = { 50, 250, 500, 1000, 2000 }

--- Creates a navigator that opens the stock Now Playing screen.
---
---@param options table Dependencies: `appletManager`, `framework`,
---  `timerFactory(delay, fn, once)`, `transition`, optional `log` and
---  optional `getGeneration()` returning the current playback generation.
---@return table navigation New Navigation instance with no pending request.
function new(options)
	return setmetatable({
		appletManager = options.appletManager,
		framework = options.framework,
		timerFactory = options.timerFactory,
		transition = options.transition,
		log = options.log,
		getGeneration = options.getGeneration,
	}, Navigation)
end

--- Stops and forgets the pending retry timer, if any.
function Navigation:_cancelTimer()
	local timer = self.timer
	self.timer = nil
	if timer and timer.stop then
		timer:stop()
	end
end

--- Checks whether a request generation is still the one to act on.
---
---@param generation any Generation captured when the request was made.
---@return boolean current True when it matches the latest request and, if
---  `getGeneration` was supplied, the player's current generation.
function Navigation:_current(generation)
	return self.generation == generation
		and (not self.getGeneration or self.getGeneration() == generation)
end

--- Schedules a navigation attempt after the delay for that attempt number.
---
--- Replaces any pending timer. Gives up (logging a warning) once the
--- retry delays (50 ms to 2 s) are exhausted or the generation is stale.
---
---@param generation any Generation the attempt belongs to.
---@param attempt integer 1-based attempt index into the retry delays.
function Navigation:_schedule(generation, attempt)
	if not self:_current(generation) then
		return
	end
	local delay = RETRY_DELAYS[attempt]
	if not delay then
		if self.log then
			self.log:warn("StandaloneRadio: native Now Playing unavailable")
		end
		return
	end
	self:_cancelTimer()
	self.timer = self.timerFactory(delay, function()
		self.timer = nil
		self:_open(generation, attempt)
	end, true)
	self.timer:start()
end

--- Tries to show the stock Now Playing window for the current player.
---
--- Reschedules the next attempt while the goNowPlaying service, the current
--- player or a non-empty playlist is not yet available, or when the service
--- call fails. Does nothing when the native window is already on top.
---
---@param generation any Generation the attempt belongs to.
---@param attempt integer Attempt number used to pick the next retry delay.
function Navigation:_open(generation, attempt)
	if not self:_current(generation) then
		return
	end
	local manager = self.appletManager
	if not manager or not manager:hasService("goNowPlaying") then
		self:_schedule(generation, attempt + 1)
		return
	end

	local player = manager:callService("getCurrentPlayer")
	if not player then
		self:_schedule(generation, attempt + 1)
		return
	end

	-- Publishing precedes the async playerstatus update. Do not open the stock
	-- empty-playlist view before the native Player sees the newly owned track.
	if player.getPlaylistSize then
		local ok, size = pcall(function()
			return player:getPlaylistSize()
		end)
		if not ok or (tonumber(size) or 0) < 1 then
			self:_schedule(generation, attempt + 1)
			return
		end
	end

	-- Avoid even a moveToTop call when the stock window is already current.
	-- If it is elsewhere in the stack, the stock service safely reuses it.
	local okApplet, nativeApplet = pcall(function()
		return manager:getAppletInstance("NowPlaying")
	end)
	if
		okApplet
		and nativeApplet
		and nativeApplet.window
		and self.framework:isCurrentWindow(nativeApplet.window)
	then
		return
	end

	local ok, result = pcall(function()
		return manager:callService("goNowPlaying", self.transition)
	end)
	if not ok or result == false then
		if self.log then
			self.log:warn(
				"StandaloneRadio: native Now Playing navigation failed: ",
				tostring(ok and "no current player" or result)
			)
		end
		self:_schedule(generation, attempt + 1)
	end
end

--- Requests navigation to Now Playing for a playback generation.
---
--- Supersedes any earlier request and schedules the first attempt (50 ms).
---
---@param generation any Playback generation; nil or false is rejected.
---@return boolean accepted True when an attempt was scheduled.
function Navigation:request(generation)
	if not generation then
		return false
	end
	self.generation = generation
	self:_schedule(generation, 1)
	return true
end

--- Cancels any pending request and its retry timer.
function Navigation:shutdown()
	self.generation = nil
	self:_cancelTimer()
end
