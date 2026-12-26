-- Test doubles that reproduce stock SqueezePlay 7.x RequestHttp/SocketHttp
-- dispatch: concat mode drops an empty 200 body and ignores 3xx; stream mode
-- delivers each chunk and then EOF; non-200 reaches the sink as (nil, err);
-- a GET 3xx in stream mode would be followed by Jive itself (reported here as
-- an error); close() reports an error only for a request still on the wire.
-- Returns a controller: routes[host:port/path] = {status, headers, chunks,
-- err, hold, endless}; timers; fire(delay); sockets; requests.
local http = { routes = {}, timers = {}, sockets = {}, requests = {} }

--- Module loader for a fake jive.ui.Timer that registers every timer in
--- http.timers.
---@return function constructor Builds a fake Timer from (delay, callback).
package.preload["jive.ui.Timer"] = function()
	return function(delay, callback)
		local timer = { delay = delay, callback = callback }
		--- Marks the fake timer as running so http.fire can trigger it.
		function timer:start()
			self.running = true
		end
		--- Marks the fake timer as stopped so http.fire skips it.
		function timer:stop()
			self.running = false
		end
		http.timers[#http.timers + 1] = timer
		return timer
	end
end

--- Fires every running fake timer whose delay equals the given value.
---
--- Each matching timer is stopped before its callback runs (one-shot).
---@param delay number Timer delay in milliseconds to match.
function http.fire(delay)
	for _, timer in ipairs(http.timers) do
		if timer.running and timer.delay == delay then
			timer.running = false
			timer.callback()
		end
	end
end

--- Module loader for a fake jive.net.RequestHttp that mimics stock dispatch.
---@return function constructor Builds a fake RequestHttp from
---   (sink, method, path, options).
package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path, options)
		options = options or {}
		local request =
			{ sink = sink, method = method, path = path, options = options }
		--- Returns the status recorded by t_setResponseHeaders.
		---@return integer|nil code HTTP status code.
		---@return string|nil line HTTP status line.
		function request:t_getResponseStatus()
			return self.code, self.line
		end
		--- Returns the sink the request was created with.
		---@return function sink Response sink.
		function request:t_getResponseSink()
			return self.sink
		end
		--- Records the response status and forwards headers to
		--- options.headersSink.
		---@param code integer HTTP status code.
		---@param line string HTTP status line.
		---@param headers table Response headers.
		function request:t_setResponseHeaders(code, line, headers)
			self.code, self.line = code, line
			if options.headersSink then
				options.headersSink(headers)
			end
		end
		--- Delivers a body (or EOF) to the sink the way stock RequestHttp does.
		---
		--- 200 bodies go to the sink (concat mode drops an empty body); a GET
		--- 301/302/307 with a nil body raises, since stock Jive would follow
		--- it; any other status calls the sink with (nil, status line).
		---@param data string|nil Body chunk, or nil for end of stream.
		function request:t_setResponseBody(data)
			local code = self.code
			if code == 200 then
				if options.stream then
					self.sink(data, nil, self)
				elseif data and data ~= "" then
					self.sink(data, nil, self)
					self.sink(nil, nil, self)
				end
			elseif
				(code == 301 or code == 302 or code == 307)
				and method == "GET"
			then
				if not data then
					error("stock automatic redirect escaped transport")
				end
			else
				self.sink(nil, self.line, self)
			end
		end
		return request
	end
end

--- Module loader for a fake jive.net.SocketHttp that serves http.routes.
---@return function constructor Builds a fake SocketHttp from
---   (jnt, host, port).
package.preload["jive.net.SocketHttp"] = function()
	return function(_, host, port)
		local socket = { host = host, port = port }
		--- Closes the fake socket and reports an error to an in-flight
		--- request's sink.
		---@param reason string|nil Error passed to the sink; defaults to
		---   "closed".
		function socket:close(reason)
			self.closed = true
			local active = self.active
			self.active = nil
			if active then
				active.sink(nil, reason or "closed")
			end
		end
		--- Serves a request from http.routes keyed by host:port/path.
		---
		--- Records the key in http.requests, asserts the route exists, then
		--- simulates an error, a held (stalled) response, an endless body, or
		--- the configured status, headers and chunks in stream or concat mode.
		---@param request table Fake RequestHttp to answer.
		function socket:fetch(request)
			local key = host .. ":" .. tostring(port) .. request.path
			http.requests[#http.requests + 1] = key
			local route = assert(http.routes[key], "unexpected request " .. key)
			self.active, self.request = request, request
			if route.err then
				self:close(route.err)
				return
			end
			if route.hold then
				return
			end
			request:t_setResponseHeaders(
				route.status or 200,
				"HTTP/1.1 " .. tostring(route.status or 200),
				route.headers or {}
			)
			local chunks = route.chunks or {}
			if route.endless then
				-- jive-concat buffers until EOF, which never comes.
				if not request.options.stream then
					self.delivered = math.huge
					return
				end
				self.delivered = 0
				while not self.closed and self.delivered < 64 * 1024 * 1024 do
					self.delivered = self.delivered + #route.endless
					request:t_setResponseBody(route.endless)
				end
				return
			end
			if request.options.stream then
				for _, chunk in ipairs(chunks) do
					if self.closed then
						return
					end
					request:t_setResponseBody(chunk)
				end
				if self.closed then
					return
				end
				self.active = nil
				request:t_setResponseBody(nil)
			else
				self.active = nil
				request:t_setResponseBody(table.concat(chunks))
			end
		end
		http.sockets[#http.sockets + 1] = socket
		return socket
	end
end

return http
