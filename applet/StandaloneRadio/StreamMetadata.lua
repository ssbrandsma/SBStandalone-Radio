local tostring = tostring
local string = require("string")

module(...)

--- Strips leading and trailing whitespace from a value's string form.
---
---@param value any Value to trim; nil becomes "".
---@return string trimmed Trimmed text.
---@return integer count Number of gsub substitutions (from gsub).
local function trim(value)
	return tostring(value or ""):gsub("^%s*(.-)%s*$", "%1")
end

--- Splits an ICY StreamTitle into title and artist.
---
--- Only the spaced " - " separator is used; the first one splits artist
--- from title. Without it the whole trimmed text is returned as the title.
---
---@param streamTitle string|nil Raw StreamTitle value.
---@return string|nil title Song title, or nil when the input is blank.
---@return string|nil artist Artist, or nil when no separator was found.
function parse(streamTitle)
	local original = trim(streamTitle)
	if original == "" then
		return nil, nil
	end

	-- Split only the conventional spaced separator. Bare hyphens commonly
	-- occur inside artist and song names and are not reliable delimiters.
	local artist, title = string.match(original, "^(.-)%s+%-%s+(.+)$")
	artist, title = trim(artist), trim(title)
	if artist ~= "" and title ~= "" then
		return title, artist
	end
	return original, nil
end
