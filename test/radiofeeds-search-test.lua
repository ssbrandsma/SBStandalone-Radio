-- Exercise the real keyboard submit handler without loading Jive's UI.
local file =
	assert(io.open("applet/StandaloneRadio/StandaloneRadioApplet.lua", "rb"))
local source = file:read("*a")
file:close()
local code = assert(
	source:match(
		"(local function urlEncode.-)function _showRadioFeedsSearch%(self,%s*entry%)"
	)
)
local submit
local textinput = setmetatable({
	--- Fake Textinput.textValue returning an opaque value object.
	---@return table value Empty placeholder.
	textValue = function()
		return {}
	end,
}, {
	--- Fake Textinput constructor that captures the submit callback.
	---@param _ table Textinput class (unused).
	---@param _ string Style name (unused).
	---@param _ table Initial value (unused).
	---@param callback fun(widget: table, value: string): boolean Submit handler
	---   stored in `submit`.
	---@return table widget Empty placeholder widget.
	__call = function(_, _, _, callback)
		submit = callback
		return {}
	end,
})
local window = { addWidget = function() end, focusWidget = function() end }
local env = setmetatable({
	Textinput = textinput,
	--- Fake Window constructor returning the shared fake window.
	---@return table window Window with no-op addWidget and focusWidget.
	Window = function()
		return window
	end,
	--- Fake Group constructor.
	---@return table group Empty placeholder widget.
	Group = function()
		return {}
	end,
	Keyboard = setmetatable({
		--- Fake Keyboard.backspace returning a placeholder button.
		---@return table button Empty placeholder widget.
		backspace = function()
			return {}
		end,
	}, {
		--- Fake Keyboard constructor.
		---@return table keyboard Empty placeholder widget.
		__call = function()
			return {}
		end,
	}),
}, { __index = _G })
local chunk
if setfenv then
	chunk = assert(loadstring(code))
	setfenv(chunk, env)
else
	chunk = assert(load(code, "RadioFeeds search UI", "t", env))
end
chunk()
local requests = {}
local applet = {
	--- No-op fake Applet:tieAndShowWindow.
	tieAndShowWindow = function() end,
	--- Fake results screen that records each search request.
	---@param _ table Applet (unused).
	---@param url string Search URL with the encoded query.
	---@param title string Window title.
	_showRadioFeedsSearchResults = function(_, url, title)
		requests[#requests + 1] = { url = url, title = title }
	end,
}
local template =
	"http://www.radiofeeds.co.uk/MyPicks/integsearchall.opml?term={QUERY}&username=forusewithstandalone&search=1&center=1"
env._showOpmlSearchInput(
	applet,
	{ title = "Search All Radio by Name", url = template },
	function(url)
		applet:_showRadioFeedsSearchResults(url, "Search All Radio by Name")
	end
)
assert(submit(nil, "BBC Radio 2"))
assert(requests[1].url == template:gsub("{QUERY}", function()
	return "BBC%20Radio%202"
end))
assert(requests[1].title == "Search All Radio by Name")
assert(submit(nil, "  Jazz & 100% + café  "))
assert(requests[2].url == template:gsub("{QUERY}", function()
	return "Jazz%20%26%20100%25%20%2B%20caf%C3%A9"
end))
assert(submit(nil, "KINK"))
assert(requests[3].url == template:gsub("{QUERY}", "KINK"))
assert(submit(nil, "   ") == false)
assert(#requests == 3)

print("RadioFeeds keyboard search encoding tests passed")
