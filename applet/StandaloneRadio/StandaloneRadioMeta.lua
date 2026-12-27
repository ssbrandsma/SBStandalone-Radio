local oo = require("loop.simple")
local lfs = require("lfs")

local AppletMeta = require("jive.AppletMeta")

local appletManager = appletManager
local jiveMain = jiveMain
local AUTOTEST_MARKER = "/tmp/standalone-radio-autotest"

module(...)
oo.class(_M, AppletMeta)

--- Reports the Jive applet API version range this applet supports.
---
---@param self table This AppletMeta instance.
---@return integer min Minimum supported Jive applet version (1).
---@return integer max Maximum supported Jive applet version (1).
function jiveVersion(self)
	return 1, 1
end

--- Supplies the applet's default settings table.
---
--- The applet starts with no stored settings; every field is optional.
---
---@param self table This AppletMeta instance.
---@return table settings Empty settings table.
function defaultSettings(self)
	return {}
end

--- Migrates stored settings from older applet versions.
---
--- Drops the obsolete `artworkBaseUrl` and `forceHttp` keys.
---
---@param self table This AppletMeta instance.
---@param settings table|nil Previously stored settings, or nil when none.
---@return table settings The cleaned settings table (created when nil).
function upgradeSettings(self, settings)
	settings = settings or {}
	settings.artworkBaseUrl = nil
	settings.forceHttp = nil
	return settings
end

--- Registers the Standalone Radio home menu item and boots standalone mode.
---
--- Adds the home menu entry, defaults the powered-off screensaver to the
--- detailed clock when the owner has not chosen one (storing the settings),
--- loads the applet and enables its preset/transport controls, and schedules
--- the startup self-test when the autotest marker file exists.
---
---@param meta table This AppletMeta instance (used to build the menu item).
function registerApplet(meta)
	jiveMain:addItem(
		meta:menuItem(
			"standaloneRadio",
			"home",
			"STANDALONE_RADIO",
			function(applet, ...)
				applet:menu()
			end,
			45,
			nil,
			"hm_appletNowPlaying"
		)
	)

	-- Stock SqueezePlay leaves the powered-off screensaver disabled. Give the
	-- standalone radio a useful power-off display without replacing a choice
	-- the owner has already made in ScreenSavers settings.
	local screenSavers = appletManager:loadApplet("ScreenSavers")
	local screenSaverSettings = screenSavers and screenSavers:getSettings()
	if
		screenSaverSettings
		and (
			not screenSaverSettings.whenOff
			or screenSaverSettings.whenOff == "false:false"
		)
	then
		screenSaverSettings.whenOff = "Clock:openDetailedClock"
		screenSavers:setSettings(screenSaverSettings)
		screenSavers:storeSettings()
	end

	-- This is a standalone radio, so its physical preset/transport controls are
	-- active immediately after boot rather than only after opening its menu.
	local applet = appletManager:loadApplet("StandaloneRadio")
	applet:enableStandaloneMode()

	if lfs.attributes(AUTOTEST_MARKER, "mode") then
		applet:scheduleStartupTest()
	end
end
