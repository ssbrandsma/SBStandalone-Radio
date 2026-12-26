-- UI adapter injection keeps navigation independent of a provider and Jive.
local M = {}
local Navigator = {}
Navigator.__index = Navigator
--- Creates an OPML navigator bound to a directory client and UI adapter.
---
---@param options table Fields client (OpmlClient), ui (adapter callbacks),
--- optional clock (defaults to os.time) and cacheTtl (seconds).
---@return table navigator Navigator instance.
function M.new(options)
	return setmetatable({
		client = options.client,
		ui = options.ui,
		serial = 0,
		contexts = {},
		clock = options.clock or os.time,
		cacheTtl = options.cacheTtl,
	}, Navigator)
end
--- Cancels the in-flight directory request, if any.
---
--- Bumps the serial so late callbacks are ignored and calls the pending
--- cancel function returned by the client.
function Navigator:cancel()
	self.serial = self.serial + 1
	if self.pending then
		self.pending()
	end
	self.pending = nil
end
--- Cancels pending work and tears down every open navigation context.
---
--- Marks contexts inactive, empties their menus and forgets them.
function Navigator:close()
	self:cancel()
	for context in pairs(self.contexts) do
		context.active = false
		if context.menu then
			context.menu:setItems({})
		end
		context.menu = nil
	end
	self.contexts = {}
end
--- Converts OPML entries into Jive menu item tables.
---
--- Audio entries play (and offer a context menu when ui.actions exists),
--- search entries open the keyboard, inline children or link/directory URLs
--- open a submenu; others become inert items. Icons are requested for the
--- first 24 entries only. An empty list yields a single "empty" item.
---
---@param entries table[]|nil Parsed OPML outline entries.
---@return table[] items Menu items with text, weight and callbacks.
function Navigator:items(entries)
	local items = {}
	for index, entry in ipairs(entries or {}) do
		local selected = entry
		local item = {
			text = selected.title and selected.title ~= "" and selected.title
				or selected.guide_id
				or selected.id
				or self.ui.text("untitled"),
			sound = "SELECT",
			weight = index,
		}
		if
			index <= 24
			and self.ui.icon
			and (selected.image or selected.icon)
		then
			item.icon = self.ui.icon(selected)
		end
		if selected.type == "audio" and self.ui.actions then
			--- Context-menu action: shows station actions for the entry.
			---
			--- Reports a conversion error through ui.error instead.
			item.cmCallback = function()
				local station, err = self.client:toStation(selected)
				if station then
					self.ui.actions(station)
				else
					self.ui.error(err)
				end
			end
		end
		if selected.type == "search" and selected.url then
			--- Opens the search keyboard for this search entry.
			item.callback = function()
				self:search(selected)
			end
		elseif selected.type == "audio" and selected.url then
			--- Converts the audio entry and starts playback via ui.play.
			---
			--- Reports a conversion error through ui.error instead.
			item.callback = function()
				local station, err = self.client:toStation(selected)
				if station then
					self.ui.play(station)
				else
					self.ui.error(err)
				end
			end
		elseif
			selected.children
			or (selected.type == "directory" and not selected.url)
		then
			--- Opens a submenu showing the entry's inline children.
			item.callback = function()
				self:open(nil, selected.title, selected.children or {})
			end
		elseif
			selected.url
			and (
				selected.type == "link"
				or selected.type == "directory"
				or selected.type == ""
			)
		then
			--- Opens a submenu that fetches the entry's linked directory URL.
			item.callback = function()
				self:open(selected.url, selected.title)
			end
		else
			item.style = "item"
		end
		items[#items + 1] = item
	end
	if #items == 0 then
		items[1] = { text = self.ui.text("empty"), style = "item", weight = 0 }
	end
	return items
end
--- Opens the search keyboard and navigates to the results URL.
---
--- Cancels pending requests first; the submit and cancel callbacks are
--- ignored when another navigation happened in the meantime.
---
---@param entry table|nil Search entry with title and url template; defaults
--- to the client's search URL.
function Navigator:search(entry)
	entry = entry
		or { title = self.ui.text("search"), url = self.client:searchUrl() }
	self:cancel()
	self.current = nil -- The keyboard deactivates its parent window.
	local identity = self.serial
	self.ui.search(entry, function(url)
		if identity == self.serial then
			self:open(url, entry.title, nil, true)
		end
	end, function()
		if identity == self.serial then
			self:cancel()
		end
	end)
end
--- Opens a directory window for a remote URL or inline children.
---
--- Refuses when 12 contexts are open or the URL is already an ancestor
--- (reports ui.error). Remote directories load asynchronously, can be
--- reloaded on resume after cacheTtl, and only the two newest remote menus
--- keep their items. Search results are flattened into station items.
---
---@param url string|nil Directory URL to fetch, or nil for inline entries.
---@param title string|nil Window title.
---@param inline table[]|nil Entries to show without fetching.
---@param search boolean|nil True when url is a search results directory.
---@return table|nil window Jive window shown, or nil when refused.
function Navigator:open(url, title, inline, search)
	local depth = 0
	for _ in pairs(self.contexts) do
		depth = depth + 1
	end
	if depth >= 12 then
		self.ui.error("OPML navigation depth limit reached")
		return nil
	end
	if url then
		for ancestor in pairs(self.contexts) do
			if ancestor.url == url or ancestor.effectiveUrl == url then
				self.ui.error("Circular OPML directory link")
				return nil
			end
		end
	end
	self:cancel()
	local window, menu = self.ui.window(title)
	self.openSerial = (self.openSerial or 0) + 1
	local context = {
		active = true,
		menu = menu,
		order = self.openSerial,
		remote = url ~= nil,
		url = url,
	}
	self.contexts[context] = true
	--- Marks the context inactive, cancelling its load if it is current.
	local function deactivate()
		if context.active then
			context.active = false
			if self.current == context then
				self:cancel()
			end
		end
	end
	self.ui.listen(window, deactivate, function()
		deactivate()
		self.contexts[context] = nil
		if self.current == context then
			self.current = nil
		end
		if context.menu then
			context.menu:setItems({})
		end
		context.menu = nil
	end, function()
		if context.resume then
			context.resume()
		end
	end)
	local root = self.client:searchUrl() and url == self.client:rootUrl()
	--- Prepends a Search item to the root directory's menu items.
	---
	---@param items table[] Menu items; modified in place.
	---@return table[] items The same list.
	local function decorate(items)
		if root then
			table.insert(items, 1, {
				text = self.ui.text("search"),
				sound = "SELECT",
				weight = -1,
				--- Opens the search keyboard from the root Search item.
				callback = function()
					self:search()
				end,
			})
		end
		return items
	end
	--- Fetches the context's directory and fills its menu.
	---
	--- Shows a loading item, stores the client's cancel function as pending,
	--- and on completion shows the entries, search stations, a podcast-empty
	--- notice, or a retry item with ui.error on failure or redirect loops.
	local function load()
		self:cancel()
		context.active = true
		self.current = context
		context.loading = true
		local identity = self.serial
		context.menu:setItems(decorate({
			{ text = self.ui.text("loading"), style = "item", weight = 0 },
		}))
		local finished = false
		local cancel = self.client:fetchDirectory(url, function(directory, err)
			if
				identity ~= self.serial
				or not context.active
				or not context.menu
			then
				return
			end
			finished = true
			self.pending = nil
			context.loading = false
			if directory and directory.url then
				for ancestor in pairs(self.contexts) do
					if
						ancestor ~= context
						and (
							ancestor.url == directory.url
							or ancestor.effectiveUrl == directory.url
						)
					then
						directory = nil
						err = "Circular OPML directory redirect"
						break
					end
				end
			end
			if not directory then
				context.menu:setItems(decorate({
					{
						text = self.ui.text("failed"),
						weight = 0,
						callback = load,
					},
				}))
				self.ui.error(err, true)
			else
				context.loaded = true
				context.loadedAt = self.clock()
				context.effectiveUrl = directory.url
				local entries = {}
				for _, entry in ipairs(directory.children or {}) do
					if not (root and entry.type == "search") then
						entries[#entries + 1] = entry
					end
				end
				if search then
					local stations = {}
					--- Recursively adds stations for audio entries to the list.
					---
					---@param children table[] OPML entries to scan.
					local function collect(children)
						for _, entry in ipairs(children) do
							if entry.type == "audio" then
								local station = self.client:toStation(entry)
								if station then
									stations[#stations + 1] = station
								end
							elseif entry.children then
								collect(entry.children)
							end
						end
					end
					collect(entries)
					context.menu:setItems(self.ui.stations(stations))
				elseif directory.format == "rss" and #entries == 0 then
					context.menu:setItems({
						{
							text = self.ui.text("podcastEmpty"),
							style = "item",
							weight = 0,
						},
					})
				else
					context.menu:setItems(decorate(self:items(entries)))
				end
				-- Keep at most two remote menu payloads. Older Back targets
				-- retain only navigation state and reload when activated.
				local loaded = {}
				for older in pairs(self.contexts) do
					if older.remote and older.loaded then
						loaded[#loaded + 1] = older
					end
				end
				table.sort(loaded, function(a, b)
					return a.order < b.order
				end)
				local excess = #loaded - 2
				for _, older in ipairs(loaded) do
					if excess > 0 and older ~= context and older.menu then
						older.menu:setItems({
							{
								text = self.ui.text("loading"),
								style = "item",
								weight = 0,
							},
						})
						older.loaded = false
						older.loading = true
						excess = excess - 1
					end
				end
			end
			context.menu:reLayout()
		end)
		if not finished and type(cancel) == "function" then
			self.pending = cancel
		end
	end
	--- Reactivates the context when its window becomes visible again.
	---
	--- Reloads remote directories that were evicted, still loading, or older
	--- than cacheTtl; otherwise just makes the context current.
	context.resume = function()
		if
			not context.active
			and url
			and (
				context.loading
				or (
					self.cacheTtl
					and context.loadedAt
					and (
						self.clock() < context.loadedAt
						or self.clock() - context.loadedAt >= self.cacheTtl
					)
				)
			)
		then
			load()
		else
			context.active = true
			self.current = context
		end
	end
	self.ui.show(window)
	if inline then
		menu:setItems(self:items(inline))
	else
		load()
	end
	return window
end
return M
