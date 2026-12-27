local Stations = require("applets.StandaloneRadio.Stations")
local PresetStore = require("applets.StandaloneRadio.PresetStore")

-- Persisted entries without a string URL are invalid, not fatal.
for _, station in ipairs({
	{ id = "a" },
	{ id = "b", url = 42 },
	{
		id = "c",
		url = {},
	},
}) do
	local ok, normalized, err = pcall(Stations.normalize, station)
	assert(ok and not normalized and err, tostring(normalized))
end
assert(
	not Stations.normalize("http://example.org/")
		and not Stations.normalize(nil)
)
local settings = {
	presets = { { id = "preset", url = "http://example.org/preset" } },
	lastPreset = 1,
	lastStation = { id = "legacy", name = "No URL" },
	favorites = { { id = "f", provider = "tunein" } },
}
local store = PresetStore.new({
	settings = settings,
	applet = { storeSettings = function() end },
	log = { info = function() end, warn = function() end },
})
assert(
	store:getLastStation().id == "preset",
	"a remembered station without url falls back to the preset"
)
settings.presets[1] = { id = "broken" }
assert(store:getPreset(1) == nil and #store:getFavorites() == 0)

-- URLs without a path (Shoutcast style) request "/" everywhere.
local bare = assert(Stations.normalize({ url = "http://198.51.100.7:8000" }))
assert(
	bare.url == "http://198.51.100.7:8000/"
		and bare.path == "/"
		and bare.port == 8000
		and bare.host == "198.51.100.7"
)
local query = assert(Stations.normalize({ url = "https://example.org?id=1" }))
assert(
	query.url == "https://example.org/?id=1"
		and query.path == "/?id=1"
		and query.port == 443
)
assert(
	Stations.normalize({ url = "http://example.org/a/b?c" }).url
		== "http://example.org/a/b?c"
)
for _, bad in ipairs({
	"http://example.org:80x",
	"http://",
	"ftp://example.org/",
	"http://exa mple.org/",
}) do
	assert(not Stations.normalize({ url = bad }), bad)
end
-- Nothing that reaches the raw request line may contain control characters.
for _, bad in ipairs({
	"http://h/a\r\nHost: x\r\n\r\nGET /b",
	"http://h/a\nb",
	"http://h/a\tb",
	"http://h/a\0",
	"http://h/a\127",
}) do
	local station, err = Stations.normalize({ url = bad })
	assert(not station and err:find("control", 1, true), bad)
end
local spaced = assert(
	Stations.normalize({ url = "http://example.org/my stream.mp3?q=a b" })
)
assert(
	spaced.url == "http://example.org/my%20stream.mp3?q=a%20b"
		and spaced.path == "/my%20stream.mp3?q=a%20b"
)
--- Module loader for an inert jive.net.RequestHttp stub.
---@return function constructor No-op constructor.
package.preload["jive.net.RequestHttp"] = function()
	return function() end
end
--- Module loader for an inert jive.net.SocketHttp stub.
---@return function constructor No-op constructor.
package.preload["jive.net.SocketHttp"] = function()
	return function() end
end
--- Module loader for an inert Resolver stub.
---@return table Resolver Module whose `new` returns an empty resolver.
package.preload["applets.StandaloneRadio.Resolver"] = function()
	return {
		--- Creates an empty fake resolver (never used by these tests).
		---@return table resolver Empty table.
		new = function()
			return {}
		end,
	}
end
local Client = require("applets.StandaloneRadio.OpmlClient")
local candidates = assert(
	Client.streamCandidates(
		"http://example.org/a.pls",
		"[playlist]\nFile1=http://198.51.100.7:8000\nFile2=http://198.51.100.8:8000?x=1\n"
	)
)
assert(
	#candidates == 2
		and candidates[1].url == "http://198.51.100.7:8000/"
		and candidates[2].url == "http://198.51.100.8:8000/?x=1"
)
--- Module loader for a json stub whose decode always fails.
---
--- UserStations must use the injected decoder instead.
---@return table json Module with a failing decode.
package.preload.json = function()
	return {
		--- Fake json.decode that raises an error if it is ever called.
		decode = function()
			error("decoder not supplied")
		end,
	}
end
local UserStations = require("applets.StandaloneRadio.UserStations")
local root = {
	schemaVersion = 1,
	revision = 1,
	stations = {
		{
			id = "bare",
			name = "Bare",
			streamUrl = "http://198.51.100.7:8000",
			enabled = true,
			order = 1,
		},
	},
}
local user = UserStations.new({
	path = "/tmp/sr-test/stations.json",
	--- Injected file reader returning a placeholder document.
	---@return string text Always "{}".
	readFile = function()
		return "{}"
	end,
	--- Injected decoder returning the test's current `root` document.
	---@return table document Current value of `root`.
	decoder = function()
		return root
	end,
})
local loaded = user:reload()
assert(
	#loaded == 1
		and loaded[1].url == "http://198.51.100.7:8000/"
		and loaded[1].path == "/"
)
root = {
	schemaVersion = 1,
	revision = 2,
	stations = {
		{
			id = "crlf",
			name = "Split",
			streamUrl = "http://h/a\r\nHost: x\r\n\r\nGET /b",
			enabled = true,
			order = 1,
		},
		{
			id = "space",
			name = "Space",
			streamUrl = "http://h/a b",
			enabled = true,
			order = 2,
		},
	},
}
loaded = user:reload()
assert(#loaded == 1 and loaded[1].id == "space" and loaded[1].path == "/a%20b")

print("Station URL validation passed")
