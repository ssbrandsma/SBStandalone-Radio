local pcall, setmetatable, tostring, type = pcall, setmetatable, tostring, type

local string = require("string")

local UrlTransport = require("applets.StandaloneRadio.UrlTransport")

module(...)

local HttpsProxyStatus = {}
HttpsProxyStatus.__index = HttpsProxyStatus

local HOST = "127.0.0.1"
local PORT = 8765
local HEALTH_PATH = "/health"
local CHECK_TIMEOUT_MS = 10000

--- Creates a checker for the local HTTPS proxy's health endpoint.
---
---@param options table Fields: log (logger, required) and onUnavailable
---  (optional fun(err), called once the first time the proxy is unhealthy).
---@return table status New HttpsProxyStatus instance, not yet checked.
function new(options)
	return setmetatable({
		log = options.log,
		onUnavailable = options.onUnavailable or function() end,
	}, HttpsProxyStatus)
end

--- Records the outcome of a health check and logs it.
---
--- Clears the in-flight flag, marks the check done and, the first time the
--- proxy is found unavailable, calls onUnavailable (later failures are silent).
---
---@param available boolean|nil True only when the proxy reported healthy.
---@param err any Error passed to onUnavailable when unavailable.
function HttpsProxyStatus:_finish(available, err)
	self.checking = false
	self.checked = true
	self.available = available == true
	self.log:info(
		"StandaloneRadio: HTTPS proxy health available=",
		tostring(self.available)
	)
	if not self.available and not self.warned then
		self.warned = true
		self.onUnavailable(err)
	end
end

--- Probes http://127.0.0.1:8765/health unless a check already ran.
---
--- Healthy means the body contains "status: OK". The result is delivered
--- asynchronously through _finish; a synchronous fetch error finishes the
--- check immediately as unavailable.
---
---@param force boolean|nil Re-check even when a previous check completed.
function HttpsProxyStatus:check(force)
	if self.checking or (self.checked and not force) then
		return
	end
	self.checking = true
	-- fetch() always completes: empty bodies, redirects and stalls included.
	local ok, fetchErr = pcall(
		UrlTransport.fetch,
		"http://" .. HOST .. ":" .. tostring(PORT) .. HEALTH_PATH,
		{
			direct = true,
			redirects = 0,
			maxBytes = 4096,
			timeoutMs = CHECK_TIMEOUT_MS,
			name = "StandaloneRadioHttpsProxyHealth",
		},
		function(body, err, info)
			-- Stock SqueezePlay does not consistently expose the numeric response
			-- status here. The local proxy's health marker is the authoritative check.
			local healthy = type(body) == "string"
				and string.find(body, "status: OK", 1, true) ~= nil
			self.log:info(
				"StandaloneRadio: HTTPS proxy health status=",
				tostring(info.status),
				" error=",
				tostring(err)
			)
			self:_finish(
				healthy,
				err or (healthy and nil or "invalid health response")
			)
		end
	)
	if not ok and self.checking then
		self:_finish(false, fetchErr)
	end
end

--- Forces a fresh health check after a transport failure on an https URL.
---
--- Non-https URLs are ignored. Marks the proxy unavailable until the new
--- check completes.
---
---@param url string|nil URL whose transport failed.
function HttpsProxyStatus:transportFailed(url)
	if
		type(url) ~= "string"
		or string.lower(string.sub(url, 1, 8)) ~= "https://"
	then
		return
	end
	self.checked = false
	self.available = false
	self:check(true)
end
