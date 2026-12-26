if not module then
	--- Minimal Lua 5.2+ shim for Lua 5.1's module().
	---
	--- Registers (or reuses) package.loaded[name] and makes it the calling
	--- chunk's _ENV, falling back to _G for globals, so module-style applet
	--- files can be loaded on newer interpreters.
	---@param name string Module name to register.
	function module(name)
		local target = package.loaded[name] or {}
		package.loaded[name] = target
		local info = debug.getinfo(2, "f")
		local index = 1
		while true do
			local upname = debug.getupvalue(info.func, index)
			if not upname then
				break
			end
			if upname == "_ENV" then
				setmetatable(target, { __index = _G })
				debug.setupvalue(info.func, index, target)
				break
			end
			index = index + 1
		end
	end
end

local root = "./applet/StandaloneRadio/"
--- Module loader that loads the real Stations module from the applet.
---@return table Stations The real Stations module.
package.preload["applets.StandaloneRadio.Stations"] = function()
	assert(loadfile(root .. "Stations.lua"))("applets.StandaloneRadio.Stations")
	return package.loaded["applets.StandaloneRadio.Stations"]
end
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
--- Module loader that loads the real UserStations module from the applet.
---@return table UserStations The real UserStations module.
package.preload["applets.StandaloneRadio.UserStations"] = function()
	assert(loadfile(root .. "UserStations.lua"))(
		"applets.StandaloneRadio.UserStations"
	)
	return package.loaded["applets.StandaloneRadio.UserStations"]
end

local UserStations = require("applets.StandaloneRadio.UserStations")
local documents, current = {}, "valid"
--- Injected file reader returning the name of the current test document.
---
--- The "contents" are a key into `documents`, which decode() looks up.
---@return string|nil text Current document key, or nil when missing.
---@return string|nil err "missing" when no document is selected.
local function readFile()
	return current, current == nil and "missing" or nil
end
--- Injected decoder mapping a document key to its prepared table.
---@param key string Document key produced by readFile.
---@return table|nil document Prepared document; raises "invalid JSON" for
---   documents marked false.
local function decode(key)
	local value = documents[key]
	if value == false then
		error("invalid JSON")
	end
	return value
end
--- Builds a stations.json row with test defaults.
---@param id string Station id, also used in the default stream URL.
---@param name string Display name.
---@param order integer Sort order.
---@param extra table|nil Fields that override or extend the defaults.
---@return table row Station row (enabled, http://example.com/<id>).
local function station(id, name, order, extra)
	local value = {
		id = id,
		name = name,
		streamUrl = "http://example.com/" .. id,
		enabled = true,
		order = order,
	}
	for key, item in pairs(extra or {}) do
		value[key] = item
	end
	return value
end

documents.valid = {
	schemaVersion = 1,
	revision = 1,
	stations = {
		station("z", "Zulu", 20),
		station("b", "Beta", 10),
		station("a", "Alpha", 10),
		station("off", "Disabled", 1, { enabled = false }),
		station("duplicate", "First", 30),
		station("duplicate", "Second", 40),
		station("bad-url", "Bad", 50, { streamUrl = "ftp://example.com/live" }),
		station(
			"too-long",
			"Long",
			51,
			{ streamUrl = "http://example.com/" .. string.rep("x", 8192) }
		),
		station("bad-utf8", "Bad\255Name", 52),
		station(
			"unicode",
			"Beyonc\195\169 FM",
			60,
			{ logoUrl = "https://example.com/logo.png" }
		),
		station(
			"local",
			"Local Logo",
			70,
			{ logoFile = "logo-123.png", codec = "aac" }
		),
	},
}
documents.changed = {
	schemaVersion = 1,
	revision = 2,
	stations = {
		station("b", "Renamed", 10, { streamUrl = "https://example.com/new" }),
	},
}
documents.empty = { schemaVersion = 1, revision = 3, stations = {} }
documents.unsupported = { schemaVersion = 2, revision = 4, stations = {} }
documents.invalid = false

local loader = UserStations.new({
	path = UserStations.limits().path,
	readFile = readFile,
	decoder = decode,
})
local list, err, changed = loader:reload()
assert(not err and changed and #list == 6)
assert(list[1].id == "a" and list[2].id == "b" and list[3].id == "z")
assert(list[5].name == "Beyonc\195\169 FM")
assert(list[6].localLogoPath == "/mnt/sbdata/config/radio/logos/logo-123.png")
assert(list[6].codec == "aac")
assert(loader:resolve("duplicate").name == "First")

local same = loader:reload()
assert(same == list)
current = "invalid"
local fallback, invalidErr = loader:reload()
assert(fallback == list and invalidErr == "invalid JSON")
current = "unsupported"
fallback, invalidErr = loader:reload()
assert(fallback == list and invalidErr == "unsupported schema version")
current = nil
fallback, invalidErr = loader:reload()
assert(fallback == list and invalidErr == "missing")

current = "changed"
local updated = loader:reload()
assert(
	#updated == 1
		and updated[1].name == "Renamed"
		and updated[1].url == "https://example.com/new"
)
assert(loader:resolve("b").name == "Renamed")
assert(loader:resolve("z") == nil)
current = "empty"
local empty = loader:reload()
assert(#empty == 0)

local limits = UserStations.limits()
assert(limits.maxBytes == 256 * 1024 and limits.maxStations == 250)
print("User station loader tests passed")

documents.directories = {
	schemaVersion = 1,
	revision = 10,
	stations = {
		station("legacy", "Legacy", 20),
		station("explicit", "Explicit", 30, { type = "station" }),
		station("directory", "Directory", 10, {
			type = "opml",
			streamUrl = "https://example.org?query=one",
			codec = "invalid",
			logoFile = "logo-123.png",
		}),
		station(
			"disabled-dir",
			"Disabled",
			5,
			{ type = "opml", enabled = false }
		),
		station("unknown", "Unknown", 1, { type = "invalid" }),
		station("badcodec", "Bad Codec", 1, { codec = {} }),
	},
}
current = "directories"
local mixed = loader:reload()
assert(
	#mixed == 3
		and mixed[1].type == "opml"
		and mixed[1].url == "https://example.org/?query=one"
)
assert(mixed[1].localLogoPath and mixed[1].codec == "auto")
assert(mixed[2].type == "station" and mixed[3].type == "station")
print(
	"Mixed custom station/directory schema, defaults, order, artwork and invalid-row isolation passed"
)

local open = io.open
local mounts = { "ubi0:ubifs /mnt/storage ubifs rw 0 0" }
--- Fake io.open that serves /proc/mounts from the `mounts` list.
---
--- Other paths are delegated to the real io.open.
---@param path string File path.
---@param ... any Remaining io.open arguments.
---@return table|nil handle Mounts handle or the real io.open result.
---@return string|nil err Error from the real io.open.
io.open = function(path, ...)
	if path == "/proc/mounts" then
		return {
			--- Fake file:lines iterating over the current `mounts` entries.
			---@return fun(): string|nil iterator Yields each mount line, then
			---   nil.
			lines = function()
				local index = 0
				return function()
					index = index + 1
					return mounts[index]
				end
			end,
			--- No-op fake file:close for /proc/mounts.
			close = function() end,
		}
	end
	return open(path, ...)
end
local dynamic = UserStations.new({
	--- Injected reader selecting a document by storage location.
	---@param path string stations.json path chosen by UserStations.
	---@return string key "valid" under /mnt/sbdata/, else "directories".
	readFile = function(path)
		return path:find("/mnt/sbdata/", 1, true) and "valid" or "directories"
	end,
	decoder = decode,
})
--- Reloads the dynamic loader and asserts which storage root it used.
---
--- Checks both the stations.json path and the uploaded-logo path for the
--- external /mnt/sbdata or internal /mnt/storage location.
---@param external boolean True when /mnt/sbdata storage is expected.
local function checkStorage(external)
	local list, err = dynamic:reload()
	assert(not err)
	assert(
		dynamic.path
			== (
				external and "/mnt/sbdata/config/radio/stations.json"
				or "/mnt/storage/standalonebase/radio/stations.json"
			)
	)
	assert(
		list[external and 6 or 1].localLogoPath
			== (
				external and "/mnt/sbdata/config/radio/logos/logo-123.png"
				or "/mnt/storage/standalonebase/radio/logos/logo-123.png"
			)
	)
end
checkStorage(false)
for _, device in ipairs({ "ubi0:sbdata", "/dev/ubi0_5" }) do
	for _, kind in ipairs({ "sbubifs", "ubifs" }) do
		mounts = {
			"ubi0:ubifs /mnt/storage ubifs rw 0 0",
			device .. " /mnt/sbdata " .. kind .. " rw 0 0",
		}
		checkStorage(true) -- same revision: changing storage must also replace cached data
	end
end
for _, line in ipairs({
	"ubi0:other /mnt/sbdata ubifs rw 0 0",
	"ubi0:other /mnt/sbdata sbubifs rw 0 0",
	"ubi0:sbdata /mnt/sbdata tmpfs rw 0 0",
	"ubi0:sbdata /mnt/sbdata-other ubifs rw 0 0",
	"ubi0:sbdata /usr/share/jive/applets ubifs rw 0 0",
	"malformed mount entry",
}) do
	mounts = { line }
	checkStorage(false)
end
mounts = { "ubi0:sbdata /mnt/sbdata ubifs rw 0 0" }
checkStorage(true)
mounts = {}
checkStorage(false) -- unmounted storage returns to internal config
--- Fake io.open for which /proc/mounts is unavailable.
---
--- Other paths are delegated to the real io.open.
---@param path string File path.
---@param ... any Remaining io.open arguments.
---@return table|nil handle Real io.open result, nil for /proc/mounts.
---@return string|nil err "unavailable" for /proc/mounts.
io.open = function(path, ...)
	if path == "/proc/mounts" then
		return nil, "unavailable"
	end
	return open(path, ...)
end
checkStorage(false)
io.open = open
print(
	"Native/legacy storage identities, invalid mounts, remounts and uploaded-logo roots follow Base"
)
