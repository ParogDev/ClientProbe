-- Minimal WoW client globals so the addon loads under busted. Dumb tables, not a client; the real check is
-- the in-game reload. Secret values are simulated: M.secret(x) returns a token issecretvalue() reports.
local M = {}

local FILES = {
	"Serialize.lua",
	"Redact.lua",
	"Data/Deny.lua",
	"Data/Allow.lua",
	"Sandbox.lua",
	"QueueFile.lua",
	"PanelModel.lua",
	"Actions.lua",
	"Watch.lua",
	"Core.lua",
}

local function newFrame()
	local f = { _events = {} }
	function f:RegisterEvent(e)
		self._events[e] = true
	end
	function f:RegisterUnitEvent(e, ...)
		self._events[e] = { ... }
	end
	function f:UnregisterAllEvents()
		self._events = {}
	end
	function f:SetScript(k, fn)
		self["_" .. k] = fn
	end
	M.frames[#M.frames + 1] = f
	return f
end

function M.secret(label)
	local token = setmetatable({}, {
		__tostring = function()
			return "secret:" .. tostring(label)
		end,
	})
	M.secrets[token] = true
	return token
end

function M.install()
	M.frames, M.chat, M.secrets, M.cvars = {}, {}, setmetatable({}, { __mode = "k" }), {}
	M.clock = 1000
	M.cached = {}
	M.units = { player = "Testchar" }
	_G.CreateFrame = newFrame
	_G.DEFAULT_CHAT_FRAME = {
		AddMessage = function(_, line)
			M.chat[#M.chat + 1] = line
		end,
	}
	_G.SlashCmdList = {}
	_G.WOW_PROJECT_ID = 18
	_G.GetBuildInfo = function()
		return "1.60.1", "70938", "Dec 1 2026", 16001
	end
	_G.C_AddOns = {
		GetAddOnMetadata = function()
			return "@project-version@"
		end,
		IsAddOnLoaded = function(name)
			return name == "!BugGrabber"
		end,
	}
	_G.date = function(fmt)
		return os.date(fmt)
	end
	_G.GetTime = function()
		return M.clock
	end
	_G.debugprofilestop = function()
		return os.clock() * 1000
	end
	_G.issecretvalue = function(v)
		return M.secrets[v] == true
	end
	_G.C_CVar = {
		GetCVar = function(name)
			return M.cvars[name]
		end,
		SetCVar = function(name, value)
			M.calls[#M.calls + 1] = "SetCVar " .. name .. " " .. tostring(value)
			if M.cvarLocked then
				return false
			end
			M.cvars[name] = value
			return true
		end,
	}
	M.calls, M.combat, M.cvarLocked = {}, false, false
	_G.InCombatLockdown = function()
		return M.combat
	end
	_G.C_UI = {
		Reload = function()
			M.calls[#M.calls + 1] = "Reload"
		end,
	}
	_G.Screenshot = function()
		M.calls[#M.calls + 1] = "Screenshot"
	end
	_G.C_Item = {
		GetItemInfo = function(id)
			return "Item " .. id, "|cffffffff|Hitem:" .. id .. "|h[Item]|h|r", 1
		end,
		IsItemDataCachedByID = function(id)
			return M.cached[id] == true
		end,
		RequestLoadItemDataByID = function(id)
			M.cached[id] = true
		end,
		PickupItem = function() end, -- exists, not on the allowlist
	}
	_G.C_Spell = {
		IsSpellDataCached = function()
			return true
		end,
		RequestLoadSpellData = function() end,
	}
	_G.C_Container = {
		GetContainerNumFreeSlots = function(bag)
			return bag + 1
		end,
		UseContainerItem = function() end,
	}
	_G.C_ChatInfo = {
		SendChatMessage = function()
			error("the mock chat was sent to")
		end,
	}
	_G.UnitName = function(unit)
		return M.units[unit]
	end
	_G.UnitHealth = function()
		return 100
	end
	_G.UnitHealthMax = function()
		return 120
	end
	_G.GetRealmName = function()
		return "Test Realm"
	end
	_G.GetNormalizedRealmName = function()
		return "TestRealm"
	end
	_G.GetGuildInfo = function()
		return nil
	end
	_G.Enum = { ItemQuality = { Poor = 0, Common = 1 } }
	_G.ITEM_QUALITY0_DESC = "Poor"
	_G.UIParent = { [0] = newproxy() }
	_G.ToggleCharacter = function(tab) -- a FrameXML Lua function
		M.calls[#M.calls + 1] = "ToggleCharacter " .. tostring(tab)
	end
	_G.ToggleAllBags = nil -- a panel function this client lacks
	_G.ItemMixin = {} -- a FrameXML mixin
	_G.ClientProbeDB = nil
	_G.ClientProbe = nil
end

-- Loads the addon files into a fresh namespace and returns it.
function M.load(withQueue)
	M.install()
	local ns = {}
	for _, file in ipairs(FILES) do
		assert(loadfile(file))("ClientProbe", ns)
	end
	if withQueue ~= nil then
		ns.queue = withQueue
	end
	-- Panel.lua is widgets only (checked in game); this stub records what Core asks of it.
	M.panel = { shown = false, refreshes = 0 }
	ns.Panel = {
		show = function()
			M.panel.shown = true
		end,
		toggle = function()
			M.panel.shown = not M.panel.shown
		end,
		isShown = function()
			return M.panel.shown
		end,
		refresh = function()
			M.panel.refreshes = M.panel.refreshes + 1
		end,
	}
	ns.Sandbox.build(_G)
	return ns
end

-- The addon's own frame (the one Core.lua registered events on).
function M.coreFrame()
	for _, f in ipairs(M.frames) do
		if f._events.ADDON_LOADED then
			return f
		end
	end
end

function M.fire(event, ...)
	local f = M.coreFrame()
	f._OnEvent(f, event, ...)
end

-- Advances the clock and runs OnUpdate until the run ends or n frames pass.
function M.frames_until_idle(n)
	local f = M.coreFrame()
	for _ = 1, n or 200 do
		if not f._OnUpdate then
			return true
		end
		M.clock = M.clock + 0.5
		f._OnUpdate(f, 0.5)
	end
	return f._OnUpdate == nil
end

return M
