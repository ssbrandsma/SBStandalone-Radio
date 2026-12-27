local tonumber, tostring, type = tonumber, tostring, type

local string = require("string")

local UrlTransport = {}
local traceOk, HttpTrace = pcall(require, "applets.StandaloneBase.HttpTrace")
--- Starts an HttpTrace record for a GET request when tracing is available.
---
---@param source string Label identifying the caller in the trace.
---@param url string Requested URL.
---@param parent table|nil Parent trace for redirects or sub-requests.
---@return table|nil trace HttpTrace handle, or nil when HttpTrace is absent.
function UrlTransport.beginTrace(source, url, parent)
	return traceOk and HttpTrace.begin(source, "GET", url, parent) or nil
end

-- RequestHttp's built-in GET redirect mutates/reuses the request and creates
-- a plain socket, bypassing HTTPS transport. Deliver redirect completion to
-- the caller instead. Keep this per-instance, before tracing wraps the request.
--- Makes a RequestHttp deliver 3xx responses to its sink instead of
--- following them internally.
---
--- Wraps t_setResponseBody so a redirect calls the sink once with
--- (nil, nil, request). Requests without t_setResponseBody are untouched.
---
---@param request table Jive RequestHttp to patch in place.
---@return table request The same request.
function UrlTransport.explicitRedirects(request)
	local original = request.t_setResponseBody
	if not original then
		return request
	end -- lightweight test doubles
	local delivered = false
	--- Swallows redirect bodies, signalling completion to the sink once.
	---
	---@param self table The patched RequestHttp.
	---@param data any Response body chunk from the socket.
	---@return any result Result of the original t_setResponseBody for non-3xx
	---  responses; nothing for redirects.
	request.t_setResponseBody = function(self, data)
		local status = self:t_getResponseStatus()
		if type(status) == "number" and status >= 300 and status < 400 then
			if not delivered then
				delivered = true
				local sink = self:t_getResponseSink()
				if sink then
					sink(nil, nil, self)
				end
			end
			return
		end
		return original(self, data)
	end
	return request
end

-- Optional Standalone Base service keeps SVG handling out of the audio applet.
--- Asks Standalone Base's getStandaloneImageURL service for a renderable
--- (320x320) image URL.
---
---@param url string Image URL, possibly an SVG.
---@param mime string|nil MIME type hint passed to the service.
---@return string url Service result, or the input URL when the applet
---  manager or service is unavailable or fails.
function UrlTransport.renderSvgUrl(url, mime)
	local manager = appletManager
	if not manager then
		return url
	end
	local ok, result = pcall(function()
		return manager:callService("getStandaloneImageURL", url, 320, 320, mime)
	end)
	return ok and result or url
end

local PROXY_PREFIX = "http://127.0.0.1:8765/https/"
local MAX_ARTWORK_URL_BYTES = 383

-- One shared local HLS route for every directory. The native relay validates
-- manifests, redirects, containers and actual public socket destinations.
--- Maps an HLS playlist URL onto the local relay route.
---
--- Accepts plain http/https URLs and existing proxy /http(s)/ forms and
--- returns http://127.0.0.1:8765/hls/<scheme>/<rest>. URLs already on the
--- /hls/ route are returned unchanged.
---
---@param url any Playlist URL.
---@return string|nil hlsUrl Relay URL, or nil when the URL is not a string,
---  longer than 4095 bytes, contains whitespace/control characters, a
---  fragment, a backslash or userinfo.
function UrlTransport.hlsUrl(url)
	if type(url) ~= "string" then
		return nil
	end
	if url:match("^http://127%.0%.0%.1:8765/hls/") then
		return url
	end
	local wrapped, source =
		url:match("^http://127%.0%.0%.1:8765/(https?)/(.+)$")
	if wrapped then
		url = wrapped .. "://" .. source
	end
	if #url > 4095 or url:find("[%c%s]") then
		return nil
	end
	local scheme, rest = url:match("^(https?)://(.+)$")
	if
		not scheme
		or rest:find("[#\\]")
		or (rest:match("^[^/]+") or ""):find("@", 1, true)
	then
		return nil
	end
	return "http://127.0.0.1:8765/hls/" .. scheme .. "/" .. rest
end

--- Strips leading and trailing whitespace from a value's string form.
---
---@param value any Value to trim; nil becomes "".
---@return string trimmed Trimmed text.
---@return integer count Number of gsub substitutions (from gsub).
local function trim(value)
	return tostring(value or ""):gsub("^%s*(.-)%s*$", "%1")
end

--- Tells whether an http(s) URL points at localhost, 127.0.0.1 or 0.0.0.0.
---
---@param url string URL to inspect.
---@return boolean isLocal True for a loopback/unspecified host.
local function localHost(url)
	local host = string.match(string.lower(url), "^https?://([^/:]+)")
	host = string.lower(host or "")
	return host == "localhost" or host == "127.0.0.1" or host == "0.0.0.0"
end

--- Masks userinfo, query and fragment of a URL for logging.
---
--- Also masks userinfo embedded in proxied 127.0.0.1:8765 paths.
---
---@param url any URL to redact; non-strings are passed through tostring.
---@return string redacted Log-safe URL.
function UrlTransport.redact(url)
	if type(url) ~= "string" then
		return tostring(url)
	end
	url = string.gsub(url, "^(https?://)[^/@]+@", "%1[redacted]@")
	-- Proxied forms carry the original authority in the path.
	url = string.gsub(
		url,
		"^(http://127%.0%.0%.1:8765/[%w/]-https?/)[^/@]+@",
		"%1[redacted]@"
	)
	return (string.gsub(url, "([%?#]).*$", "%1[redacted]"))
end

-- URLs published to Base are readable by LAN clients: drop userinfo and the
-- query/fragment, which commonly carry listener tokens or signatures.
--- Strips userinfo, query and fragment from a URL before publishing it.
---
--- Also removes userinfo from the original authority inside local proxy
--- paths. Non-URL strings keep only their part before ? or #.
---
---@param url any URL to sanitise.
---@return string|nil url Sanitised URL, or nil for non-strings.
function UrlTransport.publicUrl(url)
	if type(url) ~= "string" then
		return nil
	end
	local scheme, authority, path =
		string.match(url, "^(%a[%w%+%.%-]*://)([^/%?#]*)(.*)$")
	if not scheme then
		return (string.match(url, "^[^%?#]*"))
	end
	authority = string.gsub(authority, "^.*@", "")
	path = string.match(path, "^[^%?#]*")
	if string.lower(scheme .. authority) == "http://127.0.0.1:8765" then
		path = string.gsub(path, "^(/[%w/]-https?/)[^/@]+@", "%1")
	end
	return scheme .. authority .. path
end

--- Tells whether a value is a string starting with "https://" (any case).
---
---@param url any Value to test.
---@return boolean https True for https URLs.
function UrlTransport.isHttps(url)
	return type(url) == "string"
		and string.lower(string.sub(url, 1, 8)) == "https://"
end

--- Translates a URL into one the stock HTTP client can fetch.
---
--- Trims it, passes it through renderSvgUrl and rewrites public https URLs
--- to the local sbproxy prefix. Already-proxied, local, non-https or
--- unparsable URLs are returned as they are (best effort).
---
---@param url any URL to translate; non-strings are returned unchanged.
---@param log table|nil Logger used to note proxied URLs.
---@return any url Translated URL (or the unchanged input).
function UrlTransport.transportUrl(url, log)
	if type(url) ~= "string" then
		return url
	end
	url = trim(url)
	if
		url == ""
		or string.lower(string.sub(url, 1, #PROXY_PREFIX)) == PROXY_PREFIX
	then
		return url
	end
	url = UrlTransport.renderSvgUrl(url)
	if not UrlTransport.isHttps(url) or localHost(url) then
		return url
	end
	if
		not string.match(
			string.lower(url),
			"^https://[%w%.%-]+[:%d]*[/#%?]?.*$"
		)
	then
		return url
	end
	if log then
		log:info(
			"StandaloneRadio: HTTPS via sbproxy: ",
			UrlTransport.redact(url)
		)
	end
	return PROXY_PREFIX .. string.sub(url, 9)
end

-- Return a URL suitable for the stock playerstatus artwork field. This is
-- deliberately stricter than transportUrl(), which preserves unsupported
-- inputs for callers that only want best-effort translation.
--- Validates and translates a URL for the playerstatus artwork field.
---
--- Requires an http(s) URL without whitespace or userinfo, with a plain
--- host[:port] authority and at most 383 bytes before and after
--- translation through transportUrl.
---
---@param url any Candidate artwork URL.
---@param log table|nil Logger passed to transportUrl.
---@return string|nil url Fetchable http URL, or nil when rejected.
function UrlTransport.artworkUrl(url, log)
	if type(url) ~= "string" then
		return nil
	end
	url = trim(url)
	if
		url == ""
		or #url > MAX_ARTWORK_URL_BYTES
		or string.find(url, "[%s%z]")
	then
		return nil
	end
	local scheme, authority = string.match(url, "^(https?)://([^/%?#]+)")
	if not scheme or not authority or string.find(authority, "@", 1, true) then
		return nil
	end
	if not string.match(authority, "^[%w%.%-]+:?%d*$") then
		return nil
	end
	local translated = UrlTransport.transportUrl(url, log)
	if
		type(translated) ~= "string"
		or not string.match(translated, "^http://[^/]+/?.*$")
		or #translated > MAX_ARTWORK_URL_BYTES
	then
		return nil
	end
	return translated
end

--- Splits a plain http URL into host, port and request path.
---
--- Drops any fragment and collapses a leading "//" in the path so
--- RequestHttp cannot reinterpret it.
---
---@param url any URL of the form http://host[:port]/path.
---@return table|nil parsed Fields host, port (default 80), path and url.
---@return string|nil err Error when the URL is missing or not http.
function UrlTransport.parseHttp(url)
	if type(url) ~= "string" then
		return nil, "URL required"
	end
	local host, port, path = string.match(url, "^http://([^/:]+):?(%d*)(/.*)$")
	if not host then
		return nil, "URL must be HTTP with a path"
	end
	-- RequestHttp re-parses the path: it puts a fragment on the request line
	-- and reads a leading "//" as a new authority that replaces the Host.
	path = string.gsub(string.match(path, "^[^#]*"), "^//+", "/")
	return { host = host, port = tonumber(port) or 80, path = path, url = url }
end

--- Translates and parses a URL into request parameters.
---
---@param url string Original URL (https URLs are routed via the proxy).
---@param log table|nil Logger passed to transportUrl.
---@return table|nil parsed parseHttp result plus hostHeader, originalUrl
---  and proxied (true when the URL was rewritten).
---@return string|nil err Parse error when the URL cannot be requested.
function UrlTransport.forRequest(url, log)
	local translated = UrlTransport.transportUrl(url, log)
	local parsed, err = UrlTransport.parseHttp(translated)
	if not parsed then
		return nil, err
	end
	parsed.hostHeader = parsed.host
		.. ((parsed.port ~= 80) and (":" .. tostring(parsed.port)) or "")
	parsed.originalUrl = url
	parsed.proxied = translated ~= url
	return parsed
end

--- Returns the local HTTPS proxy URL prefix.
---
---@return string prefix "http://127.0.0.1:8765/https/".
function UrlTransport.proxyPrefix()
	return PROXY_PREFIX
end

--- Looks up a response header case-insensitively.
---
---@param headers table|nil Header table from RequestHttp.
---@param name string Lowercase header name.
---@return any value Header value, or nil when absent.
local function header(headers, name)
	for key, value in pairs(headers or {}) do
		if string.lower(tostring(key)) == name then
			return value
		end
	end
end

--- Tells whether an HTTP status is a 3xx redirect.
---
---@param status any Response status.
---@return boolean redirect True for numeric statuses 300-399.
local function isRedirect(status)
	return type(status) == "number" and status >= 300 and status < 400
end

-- One bounded GET for small resources. Stock concat mode never completes an
-- empty 200 or a 3xx and buffers without limit, so this uses stream mode,
-- caps bytes while reading, applies a wall-clock deadline and follows
-- redirects with a fresh request per hop. callback(body, err, info) runs
-- exactly once unless the returned cancel function is called first.
-- options: log, resolver, maxBytes, timeoutMs, redirects, accept, name,
-- userAgent, trace, direct (first hop is a fixed HTTP URL; no translation).
--- Performs one bounded GET, following redirects with fresh requests.
---
--- Each hop resolves the host (via options.resolver when given), opens a
--- SocketHttp and streams the body up to options.maxBytes (default 64 KiB).
--- Redirects (default max 5) must stay on http(s), must not loop and must
--- not point at localhost. An optional Jive Timer enforces timeoutMs.
---
---@param url string URL to fetch; with options.direct the first hop must
---  already be a plain http URL and is not translated.
---@param options table|nil log, resolver, maxBytes, timeoutMs, redirects,
---  accept, name, userAgent, trace, direct.
---@param callback fun(body: string|nil, err: string|nil, info: table)
---  Called exactly once (unless cancelled); info has url, proxied, status
---  and headers.
---@return function cancel Stops the timer and closes the socket without
---  calling callback.
function UrlTransport.fetch(url, options, callback)
	options = options or {}
	local RequestHttp = require("jive.net.RequestHttp")
	local SocketHttp = require("jive.net.SocketHttp")
	local timerOk, Timer = pcall(require, "jive.ui.Timer")
	local maxBytes, hops = options.maxBytes or 65536, options.redirects or 5
	local finished, timer, socket, info, visited =
		false, nil, nil, {}, { [url] = true }
	--- Closes a socket on the next event-loop turn, ignoring errors.
	---
	--- Stock SocketHttp keeps using its receive request after headersSink and
	--- sink callbacks return, and close() clears it, so closing inside them
	--- would break the stock read task.
	---
	---@param target table|nil SocketHttp to close.
	---@param reason string Close reason passed to the socket.
	local function closeSocket(target, reason)
		if not (target and target.close) then
			return
		end
		--- Closes the socket now, ignoring errors.
		local function close()
			pcall(function()
				target:close(reason)
			end)
		end
		if timerOk then
			Timer(1, close, true):start()
		else
			close()
		end
	end
	--- Completes the fetch once: stops the timer and calls callback.
	---
	---@param body string|nil Response body on success.
	---@param err string|nil Error message on failure.
	local function finish(body, err)
		if finished then
			return
		end
		finished = true
		if timer then
			timer:stop()
			timer = nil
		end
		callback(body, err, info)
	end
	--- Starts one request hop: parses or translates the URL, then resolves it.
	---
	--- Finishes with the parse error when the URL cannot be requested.
	---
	---@param current string URL for this hop.
	---@param hop integer Zero-based redirect count.
	local function attempt(current, hop)
		local target, targetErr
		if hop == 0 and options.direct then
			target, targetErr = UrlTransport.parseHttp(current)
		else
			target, targetErr = UrlTransport.forRequest(current, options.log)
		end
		if not target then
			finish(nil, targetErr)
			return
		end
		info = { url = current, proxied = target.proxied }
		--- Opens a socket to the resolved address and sends the GET request.
		---
		--- Finishes with "DNS failed" when resolution produced no address.
		---
		---@param ip string|nil Resolved address (or the host name when no
		---  resolver is used).
		local function connect(ip)
			if finished then
				return
			end
			if not ip then
				finish(nil, "DNS failed: " .. target.host)
				return
			end
			local request, own, headers
			local chunks, bytes, done = {}, 0, false
			--- Aborts the current hop once: drops buffered data, closes the
			--- socket and finishes the fetch with an error.
			---
			---@param err string Error message.
			local function fail(err)
				if done then
					return
				end
				done, chunks = true, {}
				closeSocket(own, "aborted")
				finish(nil, err)
			end
			request = RequestHttp(
				function(chunk, err)
					if done or finished then
						return
					end
					if err then
						fail(tostring(err))
						return
					end
					if chunk then
						bytes = bytes + #chunk
						if bytes > maxBytes then
							fail("response too large")
							return
						end
						chunks[#chunks + 1] = chunk
						if #chunks >= 64 then
							chunks = { table.concat(chunks) }
						end
						return
					end
					done = true
					local status = request:t_getResponseStatus()
					info.status, info.headers = status, headers
					if isRedirect(status) then
						closeSocket(own, "redirect complete")
						local location = header(headers, "location")
						local okUrl, URL = pcall(require, "socket.url")
						local nextUrl = okUrl
							and type(location) == "string"
							and location ~= ""
							and URL.absolute(current, location)
						if
							hop >= hops
							or type(nextUrl) ~= "string"
							or not string.match(nextUrl, "^https?://")
							or visited[nextUrl]
							or localHost(nextUrl)
						then
							finish(
								nil,
								"redirect failed HTTP " .. tostring(status)
							)
							return
						end
						visited[nextUrl] = true
						attempt(nextUrl, hop + 1)
						return
					end
					finish(table.concat(chunks), nil)
				end,
				"GET",
				target.path,
				{
					stream = true,
					headers = {
						Host = target.hostHeader
							or (
								target.host
								.. (
									(target.port ~= 80)
										and (":" .. tostring(target.port))
									or ""
								)
							),
						Accept = options.accept or "*/*",
						Connection = "close",
					},
					--- Stores response headers and aborts early when
					--- Content-Length exceeds maxBytes on a non-redirect
					--- response.
					---
					---@param values table Response headers.
					headersSink = function(values)
						headers = values
						local length =
							tonumber(header(values, "content-length") or "")
						if
							length
							and length > maxBytes
							and not isRedirect(request:t_getResponseStatus())
						then
							fail("response too large")
						end
					end,
				}
			)
			UrlTransport.explicitRedirects(request)
			request._standaloneTrace = options.trace
			own = SocketHttp(
				jnt,
				ip,
				target.port,
				options.name or "StandaloneRadioFetch"
			)
			if options.userAgent then
				--- Supplies the custom User-Agent header for this socket's
				--- requests.
				---
				---@return table headers Extra request headers.
				own.t_getSendHeaders = function()
					return { ["User-Agent"] = options.userAgent }
				end
			end
			socket = own
			local ok, fetchErr = pcall(function()
				own:fetch(request)
			end)
			if not ok then
				fail(tostring(fetchErr))
			end
		end
		if options.resolver then
			options.resolver:resolve(target.host, connect)
		else
			connect(target.host)
		end
	end
	if timerOk and options.timeoutMs then
		timer = Timer(options.timeoutMs, function()
			if finished then
				return
			end
			local active = socket
			finish(nil, "timeout")
			closeSocket(active, "timeout")
		end, true)
		timer:start()
	end
	attempt(url, 0)
	return function()
		if finished then
			return
		end
		finished = true
		if timer then
			timer:stop()
			timer = nil
		end
		closeSocket(socket, "cancelled")
	end
end

return UrlTransport
