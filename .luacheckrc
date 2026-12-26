-- luacheck for a WoW: Forever addon. Run from this folder (tools\lua.ps1 does): the generated globals list
-- lives in the scaffolding root; standalone (CI in this repo) falls back to a short list.
std = "lua51"
max_line_length = 140
codes = true
ignore = {
	"212/self", -- unused self
	"212/_.*", -- unused args named _x
	"211/_.*", -- unused locals named _x
}

local ok, wow = pcall(dofile, "../../tools/luacheck-wow-globals.lua")
if ok and type(wow) == "table" then
	read_globals = {}
	for _, g in ipairs(wow.read_globals) do
		if g ~= "SlashCmdList" then
			read_globals[#read_globals + 1] = g
		end
	end
else
	-- CI in this repo runs standalone: every global the addon touches must be here.
	read_globals = {
		"CreateFrame", "C_AddOns", "C_CVar", "C_Item", "C_Spell", "C_Secrets", "GetBuildInfo", "WOW_PROJECT_ID",
		"date", "GetTime", "debugprofilestop", "issecretvalue", "issecrettable", "UIParent",
		"C_UI", "Screenshot", "InCombatLockdown",
		"C_UnitAuras", "C_ChatInfo", "IsInInstance", "UnitExists", "UnitCastingInfo", "UnitChannelInfo",
		"UnitInParty", "Ambiguate",
	}
end
read_globals[#read_globals + 1] = "DEFAULT_CHAT_FRAME"

globals = { "ClientProbeDB", "SLASH_CLIENTPROBE1", "SLASH_CLIENTPROBE2", "SlashCmdList" }

files["Data/Allow.lua"] = { max_line_length = false }
files["tests/"] = { std = "+busted", globals = { "ClientProbeDB", "_G" } }
exclude_files = { ".luacheckrc", ".release/" }
