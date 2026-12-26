local Binding = require("applets.StandaloneBase.OwnershipBinding")
local M = {}
--- Binds the stream player to the shared StandaloneBase ownership protocol.
---
--- Builds an OwnershipBinding with owner "radio" whose hooks fence, stop and
--- release the radio's producer (direct stream or HLS proxy session).
---
---@param o table|nil Binding options; `o.player` is the StreamPlayer, plus
---  `getPlayback`, optional `hlsStop(generation, done)` and the options
---  OwnershipBinding.new expects.
---@return table|nil binding The ownership binding, or nil when `o` has no
---  player or the binding could not be created/attached.
function M.new(o)
	if not o or not o.player then
		return nil
	end
	local radio = o.player
	return Binding.new(o, {
		owner = "radio",
		--- Attaches the new binding to the player as its ownership gate.
		---
		---@param gate table OwnershipBinding instance to install on the player.
		---@return boolean ok Result of StreamPlayer:configureOwnership(gate).
		attach = function(gate)
			return radio:configureOwnership(gate)
		end,
		--- Invalidates in-flight radio work before ownership changes hands.
		---
		---@return boolean ok Result of StreamPlayer:ownershipFence().
		fence = function()
			return radio:ownershipFence()
		end,
		--- Confirms the radio's audio producer has stopped.
		---
		--- For HLS stations it delegates to `o.hlsStop` (failing when that
		--- is absent); for direct streams it reports success only when
		--- Playback has no open stream, no station is pending and no
		--- reconnect timer is armed.
		---
		---@param done fun(ok: boolean) Called once with the stop result.
		stopProducer = function(done)
			-- Direct stream producer is the closed Playback stream. HLS proxy
			-- sessions need an explicit qualified asynchronous shutdown driver.
			if radio.ownershipStation and radio.ownershipStation.hls then
				if not o.hlsStop then
					done(false)
					return
				end
				o.hlsStop(radio.generation, done)
			else
				local playback = o.getPlayback()
				done(
					playback ~= nil
						and playback.stream == nil
						and radio.pendingStation == nil
						and not radio.reconnectTimer
				)
			end
		end,
		--- Releases the radio's playback hooks and reports the outcome.
		---
		---@param done fun(ok: boolean) Called with the result of
		---  StreamPlayer:ownershipReleaseHooks().
		releaseHooks = function(done)
			done(radio:ownershipReleaseHooks())
		end,
		--- Notifies the player that the radio has been granted ownership.
		grant = function()
			radio:ownershipGranted()
		end,
	})
end
return M
