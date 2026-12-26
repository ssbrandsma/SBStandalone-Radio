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

function new(options)
	return setmetatable({
		log = options.log,
		onUnavailable = options.onUnavailable or function() end,
	}, HttpsProxyStatus)
end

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
