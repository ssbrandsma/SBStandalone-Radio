local Stations = require("applets.StandaloneRadio.Stations")
local PresetStore = require("applets.StandaloneRadio.PresetStore")

-- Persisted entries without a string URL are invalid, not fatal.
for _, station in ipairs({{id="a"}, {id="b", url=42}, {id="c", url={}}}) do
    local ok, normalized, err = pcall(Stations.normalize, station)
    assert(ok and not normalized and err, tostring(normalized))
end
assert(not Stations.normalize("http://example.org/") and not Stations.normalize(nil))
local settings = {presets={{id="preset", url="http://example.org/preset"}}, lastPreset=1,
    lastStation={id="legacy", name="No URL"}, favorites={{id="f", provider="tunein"}}}
local store = PresetStore.new({settings=settings, applet={storeSettings=function() end},
    log={info=function() end, warn=function() end}})
assert(store:getLastStation().id == "preset", "a remembered station without url falls back to the preset")
settings.presets[1] = {id="broken"}
assert(store:getPreset(1) == nil and #store:getFavorites() == 0)

print("Station URL validation passed")
