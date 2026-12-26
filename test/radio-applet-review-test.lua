-- Load the complete applet module through Jive's module() semantics: the
-- applet env inherits jive.Applet, whose loop MetaClass has no __index, so
-- unlocalized base functions are nil exactly as on the device.
local actions,pending,started,fetched={}, {}, {}, 0
local nowPlayingOptions,streamOptions,currentPlayer,userStation
local function stub(name,value) package.loaded[name]=nil;package.preload[name]=function() return value end end
local function widget() return {addWidget=function() end,show=function() end,hide=function() end,
    start=function() end,stop=function() end,addListener=function() end,setComparator=function() end} end
local factory=setmetatable({}, {__call=function() return widget() end})
stub("loop.simple",{class=function(M,super) return setmetatable(M,{__index=super}) end})
stub("jive.Applet",setmetatable({}, {__call=function() end}))
stub("jive.ui.Framework",{constants=function(M)
        M.EVENT_UNUSED,M.EVENT_CONSUME,M.EVENT_WINDOW_POP="unused","consume","pop"
        M.EVENT_WINDOW_ACTIVE,M.EVENT_WINDOW_INACTIVE,M.EVENT_IR_PRESS="active","inactive","ir"
    end,
    addActionListener=function(_,name,_,callback) actions[name]=callback;return name end,
    addListener=function() return "ir" end,getAction=function() end})
for _,name in ipairs({"Group","Keyboard","Label","Popup","SimpleMenu","Textinput","Timer"}) do stub("jive.ui."..name,factory) end
stub("jive.ui.Window",setmetatable({transitionPushLeft="push"}, {__call=function() return widget() end}))
stub("jive.utils.log",{logger=function() return {info=function() end,warn=function() end,debug=function() end} end})
local function client()
    return {resolveStation=function(self,station,callback)
            pending[#pending+1]={client=self,station=station,callback=callback,generation=self.generation or 0}
        end,
        cancelPlaylist=function(self) self.generation=(self.generation or 0)+1 end}
end
local isPlaylistUrl=function(url)
    local path=string.match(string.lower(tostring(url or "")),"^[^?#]+") or ""
    return string.match(path,"%.m3u8?$")~=nil or string.match(path,"%.pls$")~=nil
end
stub("applets.StandaloneRadio.OpmlClient",{new=client,isPlaylistUrl=isPlaylistUrl})
stub("applets.StandaloneRadio.OpmlProviders",{get=function() return {} end})
stub("applets.StandaloneRadio.LogoCache",{new=function() return {ensure=function() end} end})
stub("applets.StandaloneRadio.NativeNowPlaying",{new=function() return {request=function() end,shutdown=function() end} end})
stub("applets.StandaloneRadio.HttpsProxyStatus",{new=function() return {check=function() end} end})
stub("applets.StandaloneRadio.Countries",{})
stub("applets.StandaloneRadio.OpmlNavigator",{})
stub("applets.StandaloneRadio.Stations",{displayName=function(station) return station.name or station.id end})
stub("applets.StandaloneRadio.PresetStore",{new=function() return {getLastStation=function() return nil end,
    rememberStation=function() end,getPreset=function() return nil end,updateLogo=function() end} end})
stub("applets.StandaloneRadio.RadioBrowser",{new=function() return {recordClick=function() end} end})
stub("applets.StandaloneRadio.TrackArtwork",{new=function() return {reset=function() end,lookup=function() end} end})
stub("applets.StandaloneRadio.UserStations",{new=function() return {resolve=function() return userStation end} end})
stub("applets.StandaloneRadio.StandaloneBaseNowPlaying",{new=function(options)
    nowPlayingOptions=options
    local client={};for _,name in ipairs({"activate","updateState","updateStation","release","updateMetadata"}) do client[name]=function() end end
    return client
end})
local stream={ownsPlayback=false,stationGeneration=1,start=function(_,station) started[#started+1]=station end,
    stop=function() end,pause=function() end,play=function() end}
stub("applets.StandaloneRadio.StreamPlayer",{new=function(options) streamOptions=options;return stream end})
stub("jive.ui.Icon",function() return {} end)
stub("jive.slim.SlimServer",{getCurrentServer=function() return {fetchArtwork=function() fetched=fetched+1 end} end})
appletManager={callService=function() return currentPlayer end}
jiveMain={getSoftPowerState=function() return "on" end,setSoftPowerState=function() end}

local M=require("applets.StandaloneRadio.StandaloneRadioApplet")
local settings={}
local applet=setmetatable({getSettings=function() return settings end,setSettings=function() end,
    storeSettings=function() end,string=function(_,token) return token end}, {__index=M})
assert(applet:_ensureComponents())
applet:enableStandaloneMode()
local function complete(index,url)
    local request=assert(pending[index],"no pending resolution")
    if (request.client.generation or 0)~=request.generation then return end
    local copy={};for key,value in pairs(request.station) do copy[key]=value end
    copy.url=url;copy.requiresResolution=false
    request.callback(copy)
end

local failures={}
local function check(name,run)
    pending,started={}, {}
    local ok,err=pcall(run)
    print((ok and "PASS " or "FAIL ")..name..(ok and "" or (": "..tostring(err))))
    if not ok then failures[#failures+1]=name end
end

check("P-01 a user playlist preset resolves once and starts",function()
    userStation={id="u1",source="user",type="station",name="User",url="http://example.com/live.pls"}
    applet:_playStation({id="u1",source="user",preset=1})
    assert(#pending==1)
    complete(1,"http://example.com/live.mp3")
    assert(#pending==1,"resolved user station was re-resolved")
    assert(#started==1 and started[1].url=="http://example.com/live.mp3" and started[1].preset==1)
end)

check("P-02 a staged player is not staged again",function()
    currentPlayer={isOnStage=false,staged=0,onStage=function(self) self.staged=self.staged+1;self.isOnStage=true end}
    nowPlayingOptions.onPublished(1);nowPlayingOptions.onPublished(2)
    assert(currentPlayer.staged==1,"duplicate onStage subscriptions")
end)

check("P-07 Stop, Pause and library handoff cancel a pending start",function()
    local station={id="t",source="tunein",provider="tunein",requiresResolution=true,url="http://example.com/resolver"}
    for _,cancel in ipairs({
        function() return actions.stop() end,
        function() return actions.pause() end,
        function() streamOptions.callbacks.onCancelPending() end,
        function() streamOptions.callbacks.onHandoff() end}) do
        pending,started={}, {}
        applet:_playStation(station)
        cancel()
        complete(1,"http://example.com/live.mp3")
        assert(#started==0,"cancelled selection started playback")
    end
    pending,started={}, {}
    applet:_playStation(station);complete(1,"http://example.com/live.mp3")
    assert(#started==1)
end)

check("P-08 a connected transport copy does not replace the selection",function()
    local selected={id="lb",url="http://lb.example/stream"}
    streamOptions.callbacks.onSelected(selected,1)
    streamOptions.callbacks.onConnected({id="lb",url="http://edge.example/stream?token=x"},1)
    assert(applet.lastStation==selected,"resume would use the transient URL")
end)

check("P-10 custom station icons are created",function()
    assert(applet:_customItemIcon({remoteLogo="http://example.com/logo.png"}),"require is not visible to the applet")
    assert(fetched==1)
end)

check("preset saved popup keeps its default duration",function()
    local shown
    local saved={_ensureComponents=applet._ensureComponents,streamPlayer=applet.streamPlayer,presetStore=applet.presetStore,
        logoCache=applet.logoCache,string=applet.string,_refreshMenu=applet._refreshMenu,_showPopup=applet._showPopup}
    applet._ensureComponents=function() return true end
    applet.streamPlayer={getCurrentStation=function() return {id="p",name="P",url="http://example.com/p"} end}
    applet.presetStore={assign=function() return true end,updateLogo=function() end}
    applet.logoCache={ensure=function() end}
    applet.string=function() return "Saved to preset %d" end
    applet._refreshMenu=function() end
    applet._showPopup=function(_,text,duration) shown={text=text,duration=duration} end
    local ok,err=pcall(applet._assignPreset,applet,3)
    for key,value in pairs(saved) do applet[key]=value end
    assert(ok,err)
    assert(shown and shown.text=="Saved to preset 3",tostring(shown and shown.text))
    assert(shown.duration==nil,"popup duration was "..tostring(shown.duration))
end)

assert(#failures==0,"failed: "..table.concat(failures,", "))
print("Applet review regressions passed")
