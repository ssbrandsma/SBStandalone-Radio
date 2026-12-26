-- Test doubles that reproduce stock SqueezePlay 7.x RequestHttp/SocketHttp
-- dispatch: concat mode drops an empty 200 body and ignores 3xx; stream mode
-- delivers each chunk and then EOF; non-200 reaches the sink as (nil, err);
-- a GET 3xx in stream mode would be followed by Jive itself (reported here as
-- an error); close() reports an error only for a request still on the wire.
-- Returns a controller: routes[host:port/path] = {status, headers, chunks,
-- err, hold, endless}; timers; fire(delay); sockets; requests.
local http = { routes = {}, timers = {}, sockets = {}, requests = {} }

package.preload["jive.ui.Timer"] = function()
	return function(delay, callback)
		local timer = { delay = delay, callback = callback }
		function timer:start()
			self.running = true
		end
		function timer:stop()
			self.running = false
		end
		http.timers[#http.timers + 1] = timer
		return timer
	end
end

function http.fire(delay)
	for _, timer in ipairs(http.timers) do
		if timer.running and timer.delay == delay then
			timer.running = false
			timer.callback()
		end
	end
end

package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path, options)
		options = options or {}
		local request =
			{ sink = sink, method = method, path = path, options = options }
		function request:t_getResponseStatus()
			return self.code, self.line
		end
		function request:t_getResponseSink()
			return self.sink
		end
		function request:t_setResponseHeaders(code, line, headers)
			self.code, self.line = code, line
			if options.headersSink then
				options.headersSink(headers)
			end
		end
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

package.preload["jive.net.SocketHttp"] = function()
	return function(_, host, port)
		local socket = { host = host, port = port }
		function socket:close(reason)
			self.closed = true
			local active = self.active
			self.active = nil
			if active then
				active.sink(nil, reason or "closed")
			end
		end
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
