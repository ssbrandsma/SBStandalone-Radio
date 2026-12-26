package.path = "./applet/StandaloneRadio/?.lua;" .. package.path

local transport = require("UrlTransport")

--- Asserts that two values are equal, reporting both on failure.
---@param actual any Value produced by UrlTransport.
---@param expected any Expected value.
local function equal(actual, expected)
	assert(
		actual == expected,
		"expected " .. tostring(expected) .. ", got " .. tostring(actual)
	)
end

equal(
	transport.transportUrl("http://example.com/a.mp3"),
	"http://example.com/a.mp3"
)
equal(
	transport.transportUrl("https://example.com/a.mp3"),
	"http://127.0.0.1:8765/https/example.com/a.mp3"
)
equal(
	transport.transportUrl("https://example.com/a/b?q=hello%20world&x=1"),
	"http://127.0.0.1:8765/https/example.com/a/b?q=hello%20world&x=1"
)
equal(
	transport.transportUrl("http://127.0.0.1:8765/https/example.com/a.mp3"),
	"http://127.0.0.1:8765/https/example.com/a.mp3"
)
equal(
	transport.transportUrl("https://localhost/private"),
	"https://localhost/private"
)
equal(transport.transportUrl("file:///tmp/image.png"), "file:///tmp/image.png")
equal(transport.transportUrl("not a url"), "not a url")
equal(transport.transportUrl("https://"), "https://")
equal(transport.transportUrl(""), "")
assert(transport.transportUrl(nil) == nil)

equal(
	transport.artworkUrl("http://example.com/a%20b.jpg?q=one%20two"),
	"http://example.com/a%20b.jpg?q=one%20two"
)
equal(
	transport.artworkUrl("https://example.com/a%20b.jpg?q=one%20two"),
	"http://127.0.0.1:8765/https/example.com/a%20b.jpg?q=one%20two"
)
equal(
	transport.artworkUrl("http://127.0.0.1:8765/https/example.com/a.jpg"),
	"http://127.0.0.1:8765/https/example.com/a.jpg"
)
assert(transport.artworkUrl("ftp://example.com/a.jpg") == nil)
assert(transport.artworkUrl("http://user:secret@example.com/a.jpg") == nil)
assert(transport.artworkUrl("not a url") == nil)

local original = { url = "https://station.example.com/live.mp3" }
equal(
	transport.transportUrl(original.url),
	"http://127.0.0.1:8765/https/station.example.com/live.mp3"
)
equal(original.url, "https://station.example.com/live.mp3")

local parsed = assert(transport.forRequest("https://example.com/listen.m3u"))
equal(parsed.host, "127.0.0.1")
equal(parsed.port, 8765)
equal(parsed.path, "/https/example.com/listen.m3u")
equal(parsed.hostHeader, "127.0.0.1:8765")

print("UrlTransport tests passed")
equal(
	transport.hlsUrl("https://example.com/live.m3u8?q=a%2Fb"),
	"http://127.0.0.1:8765/hls/https/example.com/live.m3u8?q=a%2Fb"
)
equal(
	transport.hlsUrl("http://example.com/live.m3u8"),
	"http://127.0.0.1:8765/hls/http/example.com/live.m3u8"
)
local localHls = "http://127.0.0.1:8765/hls/https/example.com/live.m3u8"
equal(transport.hlsUrl(localHls), localHls)
assert(transport.hlsUrl("file:///tmp/audio") == nil)
assert(transport.hlsUrl("https://user:secret@example.com/live.m3u8") == nil)

-- Credentials never reach logs or LAN-visible Now Playing fields.
equal(
	transport.redact("http://127.0.0.1:8765/https/user:pw@example.com/live"),
	"http://127.0.0.1:8765/https/[redacted]@example.com/live"
)
equal(
	transport.redact(
		"http://127.0.0.1:8765/hls/https/user:pw@example.com/x?token=1"
	),
	"http://127.0.0.1:8765/hls/https/[redacted]@example.com/x?[redacted]"
)
equal(
	transport.redact("https://user:pw@example.com/live"),
	"https://[redacted]@example.com/live"
)
equal(
	transport.publicUrl(
		"http://user:secret@stream.example:8000/live?listenerid=42#x"
	),
	"http://stream.example:8000/live"
)
equal(
	transport.publicUrl("https://example.org/episode.mp3?token=a%2Fb"),
	"https://example.org/episode.mp3"
)
equal(
	transport.publicUrl("http://127.0.0.1:8765/https/user:pw@example.com/live"),
	"http://127.0.0.1:8765/https/example.com/live"
)
equal(
	transport.publicUrl("http://plain.example/live"),
	"http://plain.example/live"
)
assert(transport.publicUrl(nil) == nil)
print("UrlTransport redaction and public URL tests passed")

-- Request paths never carry a fragment or an authority-like leading "//".
equal(transport.forRequest("http://h.example/logo.png#v2").path, "/logo.png")
equal(transport.forRequest("http://h.example/a.png?x=1#v2").path, "/a.png?x=1")
equal(transport.forRequest("http://h.example//cdn/x.png").path, "/cdn/x.png")
equal(
	transport.forRequest("http://h.example//cdn/x.png").hostHeader,
	"h.example"
)
equal(
	transport.forRequest("https://h.example/x#frag").path,
	"/https/h.example/x"
)
print("UrlTransport request path tests passed")
