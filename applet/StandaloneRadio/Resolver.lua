local setmetatable, tonumber, tostring, type =
	setmetatable, tonumber, tostring, type

local string = require("string")

local Process = require("jive.net.Process")
local traceOk, HttpTrace = pcall(require, "applets.StandaloneBase.HttpTrace")

local jnt = jnt

module(...)

local Resolver = {}
Resolver.__index = Resolver

--- Checks that a host name only uses letters, digits, dots and hyphens.
---
--- Rejects leading dots or hyphens, a trailing dot and empty labels ("..").
---
---@param host any Candidate host name.
---@return boolean|nil valid Truthy when the host is acceptable.
local function isValidHost(host)
	return type(host) == "string"
		and string.match(host, "^[%w%.%-]+$")
		and not string.match(host, "^%.")
		and not string.match(host, "^%-")
		and not string.match(host, "%.$")
		and not string.match(host, "%.%.")
end

--- Checks whether a string is a dotted-quad IPv4 address (octets 0-255).
---
---@param address any Candidate address.
---@return boolean|nil ipv4 Truthy for a valid IPv4 literal.
local function isIpv4(address)
	if type(address) ~= "string" then
		return false
	end

	local a, b, c, d = string.match(address, "^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
	return a
		and b
		and c
		and d
		and a >= 0
		and a <= 255
		and b >= 0
		and b <= 255
		and c >= 0
		and c <= 255
		and d >= 0
		and d <= 255
end

--- Extracts the first IPv4 answer address from nslookup output.
---
--- Only addresses after the first "Name:" line are considered, so the DNS
--- server's own address in the header is skipped.
---
---@param output string Combined stdout/stderr of nslookup.
---@return string|nil ip First valid IPv4 answer, or nil when none.
local function firstNslookupAddress(output)
	local answer = string.match(output, "Name:[%s%S]*")
	if not answer then
		return nil
	end

	for ip in string.gmatch(answer, "Address%s*%d*:%s*(%d+%.%d+%.%d+%.%d+)") do
		if isIpv4(ip) then
			return ip
		end
	end

	return nil
end

--- Creates a DNS resolver.
---
---@param options table Fields: log (logger used for DNS diagnostics).
---@return table resolver New Resolver instance.
function new(options)
	return setmetatable({
		log = options.log,
	}, Resolver)
end

--- Resolves a host by running "nslookup <host>" as a Jive Process.
---
--- Collects the output and, when the process ends, calls callback with the
--- first answer address or with nil and the read error (or nativeErr).
---
---@param host string Validated host name (passed to the shell unquoted).
---@param nativeErr any Fallback error reported when nslookup fails cleanly.
---@param callback fun(ip: string|nil, method: string, err: any) Result
---  callback; method is always "nslookup".
function Resolver:_resolveWithNslookup(host, nativeErr, callback)
	local output = ""
	local process = Process(jnt, "nslookup " .. host .. " 2>&1")

	process:read(function(chunk, err)
		if chunk then
			output = output .. chunk
			return
		end

		local ip = firstNslookupAddress(output)
		if ip then
			self.log:info(
				"StandaloneRadio: nslookup DNS resolved ",
				host,
				" to ",
				ip
			)
			callback(ip, "nslookup")
		else
			self.log:warn(
				"StandaloneRadio: nslookup DNS failed for ",
				host,
				": ",
				tostring(err or output)
			)
			callback(nil, "nslookup", err or nativeErr)
		end
	end)
end

--- Resolves a host name to an IPv4 address.
---
--- Invalid hosts fail immediately with method "invalid-host", IPv4 literals
--- are returned as-is with method "literal", others go through nslookup.
--- Every result is also reported to HttpTrace when that module is present.
---
---@param host string Host name or IPv4 literal.
---@param callback fun(ip: string|nil, method: string, err: any) Called once.
function Resolver:resolve(host, callback)
	local original = callback
	--- Wraps the caller's callback to record the DNS result in HttpTrace.
	---
	---@param ip string|nil Resolved address, or nil on failure.
	---@param method string Resolution method ("literal", "nslookup", ...).
	---@param err any Failure reason.
	---@return any result Whatever the original callback returns.
	callback = function(ip, method, err)
		if traceOk then
			HttpTrace.dns(host, ip, err)
		end
		return original(ip, method, err)
	end
	if not isValidHost(host) then
		self.log:warn("StandaloneRadio: invalid DNS host ", tostring(host))
		callback(nil, "invalid-host", "invalid host")
		return
	end
	if isIpv4(host) then
		callback(host, "literal")
		return
	end

	self:_resolveWithNslookup(host, "nslookup", callback)
end
