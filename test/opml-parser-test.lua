local parser = require("applets.StandaloneRadio.OpmlParser")
--- Parses OPML XML with the real OpmlParser.
---@param xml string Document text.
---@param limits table|nil Optional limits (nodes, bytes).
---@return table|nil directory Parsed directory, or nil on failure.
---@return string|nil err Error message on failure.
local function parse(xml, limits)
	return parser.parse(xml, limits)
end
--- Wraps outline XML in a minimal OPML document with head and body.
---@param text string Body XML.
---@return string xml Complete OPML document.
local function doc(text)
	return "<opml><head><title>Radio</title></head><body>"
		.. text
		.. "</body></opml>"
end
local simple = assert(
	parse(
		doc(
			'<outline type="audio" text="Caf&#233; &amp; Radio" URL="http://example.com/live?a=1&amp;b=2" />'
		)
	)
)
assert(simple.children[1].title == "Caf\195\169 & Radio")
assert(simple.children[1].url == "http://example.com/live?a=1&b=2")
local nested = assert(
	parse(
		doc(
			'<outline text="Folder"><outline type="link" URL="https://example.com/category" text="Remote" /></outline><outline text="Empty" />'
		)
	)
)
assert(
	nested.children[1].children[1].type == "link"
		and nested.children[2].type == "directory"
)
local missing = assert(
	parse(
		doc(
			'<outline/><outline type="audio"/><outline type="text" text="Heading"/>'
		)
	)
)
assert(not missing.children[2].url and missing.children[3].type == "text")
local unicode = assert(
	parse(
		doc(
			'<outline text="\230\151\165\230\156\172\232\170\158" TYPE="audio" Url="https://example.com/live" FORMATS="mp3" />'
		)
	)
)
assert(
	unicode.children[1].type == "audio" and unicode.children[1].formats == "mp3"
)
assert(not parse(""))
assert(not parse("<opml><body>"))
assert(not parse("<html><body/></html>"))
assert(not parse('<!DOCTYPE opml [<!ENTITY x "secret">]><opml><body/></opml>'))
-- UTF-16LE without BOM: Expat auto-detects it, so the DTD guard must not be blind to it.
--- Converts ASCII text to UTF-16LE without a BOM.
---@param text string ASCII text.
---@return string encoded Text with a NUL byte after every character.
local function utf16le(text)
	return (text:gsub(".", function(c)
		return c .. "\0"
	end))
end
local dtd16 = utf16le(
	'<?xml version="1.0" encoding="UTF-16"?><!DOCTYPE opml [<!ENTITY x "secret">]><opml><body><outline text="&x;" type="link" URL="http://example.com/a"/></body></opml>'
)
local blocked, blockedErr = parse(dtd16)
assert(not blocked and blockedErr:find("UTF-16", 1, true), tostring(blockedErr))
assert(not parse(utf16le(doc('<outline text="A"/>'))))
assert(not parse(doc('<outline text="A\0"/>')))
--- Module loader for an inert RequestHttp stub.
---@return function constructor No-op constructor.
package.preload["jive.net.RequestHttp"] = function()
	return function() end
end
--- Module loader for an inert SocketHttp stub.
---@return function constructor No-op constructor.
package.preload["jive.net.SocketHttp"] = function()
	return function() end
end
--- Module loader for an empty Resolver stub.
---@return table Resolver Stub module with new.
package.preload["applets.StandaloneRadio.Resolver"] = function()
	return {
		--- Creates an empty resolver instance.
		---@return table resolver Empty table.
		new = function()
			return {}
		end,
	}
end
local Client = require("applets.StandaloneRadio.OpmlClient")
local candidates, candidateErr =
	Client.streamCandidates("http://example.com/tune", dtd16)
assert(
	not candidates and candidateErr:find("UTF-16", 1, true),
	tostring(candidateErr)
)
assert(not parse(doc(string.rep("<outline/>", 20)), { nodes = 10 }))
assert(
	not parse(doc(string.rep("<outline>", 40) .. string.rep("</outline>", 40)))
)
-- A quoted ">" must not hide nesting from the depth limit.
local _, deepErr = parse(
	doc(string.rep('<outline text="/>">', 40) .. string.rep("</outline>", 40))
)
assert(deepErr and deepErr:find("nesting", 1, true), tostring(deepErr))
assert(
	parse(
		doc(
			string.rep('<outline text="/>">', 29)
				.. string.rep("</outline>", 29)
		)
	)
)
assert(not parse(doc("<outline/>"), { bytes = 8 }))
assert(not parse("<opml><head><status>403</status></head><body/></opml>"))
local f = assert(io.open("test/fixtures/opml/tunein-search.opml", "rb"))
local search = assert(parse(f:read("*a")))
f:close()
local station = search.children[1]
assert(station.type == "audio" and station.guide_id == "s329637")
assert(
	station.bitrate == 192
		and station.formats == "mp3"
		and station.image:match("^http")
)
assert(
	station.subtext
		and station.preset_id == "s329637"
		and station.now_playing_id == "s329637"
)
local root = assert(io.open("test/fixtures/opml/tunein-root.opml", "rb"))
local directory = assert(parse(root:read("*a")))
root:close()
assert(#directory.children >= 5 and directory.children[1].type == "link")
print(
	"OPML real XML, Unicode/entities, nesting, missing fields, provider fixtures, malformed/access errors and allocation limits passed"
)
