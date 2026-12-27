-- Test doubles that reproduce stock SqueezePlay 7.x RequestHttp/SocketHttp
-- dispatch: concat mode drops an empty 200 body and ignores 3xx; stream mode
-- delivers each chunk and then EOF; non-200 reaches the sink as (nil, err);
-- a GET 3xx in stream mode would be followed by Jive itself (reported here as
-- an error); close() reports an error only for a request still on the wire.
-- Returns a controller: routes[host:port/path] = {status, headers, chunks,
-- err, hold, endless}; timers; fire(delay); sockets; requests; taskErrors.
--
-- Like stock SocketHttp, the socket keeps its receive request in
-- t_httpRecvRequest, close() sets it to false, and the read task goes on using
-- it after headersSink and each body sink call returns. Closing inside those
-- callbacks therefore breaks the stock read task; such failures are recorded
-- in taskErrors (on the device they happen in the network thread, not inside
-- the caller's fetch). Pending 1 ms timers run between reads, as the event
-- loop does on the device.
local http = { routes={}, timers={}, sockets={}, requests={}, taskErrors={} }

package.preload["jive.ui.Timer"] = function()
	return function(delay, callback)
		local timer = { delay=delay, callback=callback }
		function timer:start() self.running = true end
		function timer:stop() self.running = false end
		http.timers[#http.timers + 1] = timer
		return timer
	end
end

function http.fire(delay)
	for _, timer in ipairs(http.timers) do
		if timer.running and timer.delay == delay then timer.running = false; timer.callback() end
	end
end

package.preload["jive.net.RequestHttp"] = function()
	return function(sink, method, path, options)
		options = options or {}
		local request = { sink=sink, method=method, path=path, options=options }
		function request:t_getResponseStatus() return self.code, self.line end
		function request:t_getResponseSink() return self.sink end
		function request:t_getResponseSinkMode() return options.stream and "jive-by-chunk" or "jive-concat" end
		function request:t_setResponseHeaders(code, line, headers)
			self.code, self.line = code, line
			if options.headersSink then options.headersSink(headers) end
		end
		function request:t_setResponseBody(data)
			local code = self.code
			if code == 200 then
				if options.stream then self.sink(data, nil, self)
				elseif data and data ~= "" then self.sink(data, nil, self); self.sink(nil, nil, self) end
			elseif (code == 301 or code == 302 or code == 307) and method == "GET" then
				if not data then error("stock automatic redirect escaped transport") end
			else
				self.sink(nil, self.line, self)
			end
		end
		return request
	end
end

package.preload["jive.net.SocketHttp"] = function()
	return function(_, host, port)
		local socket = { host=host, port=port, t_httpRecvRequest=false }
		-- What stock t_rcvHeaders/t_rcvResponse do after a callback returns.
		local function stockContinues(self)
			local ok, err = pcall(function() return self.t_httpRecvRequest:t_getResponseSinkMode() end)
			if not ok then http.taskErrors[#http.taskErrors + 1] = tostring(err) end
			return ok
		end
		-- The event loop runs due timers between socket reads, but never inside
		-- another socket's callback (a fetch started from a sink is nested).
		local function eventLoop(self)
			if http.depth == 1 then http.fire(1) end
			return not self.closed
		end
		function socket:close(reason)
			self.closed = true
			self.t_httpRecvRequest = false
			local active = self.active
			self.active = nil
			if active then active.sink(nil, reason or "closed") end
		end
		local fetch
		function socket:fetch(request)
			http.depth = (http.depth or 0) + 1
			local ok, err = pcall(fetch, self, request)
			http.depth = http.depth - 1
			if not ok then error(err, 0) end
		end
		function fetch(self, request)
			local key = host .. ":" .. tostring(port) .. request.path
			http.requests[#http.requests + 1] = key
			local route = assert(http.routes[key], "unexpected request " .. key)
			self.active, self.request, self.t_httpRecvRequest = request, request, request
			if route.err then self:close(route.err); return end
			if route.hold then return end
			request:t_setResponseHeaders(route.status or 200, "HTTP/1.1 " .. tostring(route.status or 200), route.headers or {})
			if not stockContinues(self) or not eventLoop(self) then return end
			local chunks = route.chunks or {}
			if route.endless then
				-- jive-concat buffers until EOF, which never comes.
				if not request.options.stream then self.delivered = math.huge; return end
				self.delivered = 0
				while not self.closed and self.delivered < 64 * 1024 * 1024 do
					self.delivered = self.delivered + #route.endless
					request:t_setResponseBody(route.endless)
					if not stockContinues(self) or not eventLoop(self) then return end
				end
				return
			end
			if request.options.stream then
				for _, chunk in ipairs(chunks) do
					if self.closed then return end
					request:t_setResponseBody(chunk)
					if not stockContinues(self) or not eventLoop(self) then return end
				end
				if self.closed then return end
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
