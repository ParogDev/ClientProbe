-- Names a probe may never call, whatever their name says. One row per row of the denylist in the design spec.
-- The sandbox checks this before the allowlist at run time, and tools/gen_allow.py reads this file so that
-- Data/Allow.lua never lists a denied name. Keep it a plain table literal: the generator parses it as data.
local _, ns = ...

ns.Deny = {
	{
		id = "escape",
		why = "a way out of the sandbox or a change to global state",
		names = {
			"loadstring",
			"setfenv",
			"getfenv",
			"RunScript",
			"rawset",
			"newproxy",
			"collectgarbage",
			"debugstack",
			"debuglocals",
			"seterrorhandler",
			"hooksecurefunc",
			"securecall",
			"securecallfunction",
			"forceinsecure",
		},
		namespaces = { "coroutine" },
	},
	{
		id = "frames",
		why = "returns a frame, whose methods change the UI and can taint it",
		names = {
			"CreateFrame",
			"EnumerateFrames",
			"GetMouseFoci",
			"C_System.GetFrameStack",
			"C_UI.GetUIParent",
			"C_UI.GetWorldFrame",
		},
	},
	{
		id = "chat",
		why = "chat sending and chat text",
		namespaces = { "C_ChatInfo", "C_Club", "C_VoiceChat" },
	},
	{
		id = "trade",
		why = "mail, auction and trade",
		names = { "SendMail", "AcceptTrade" },
		namespaces = { "C_Mail", "C_AuctionHouse", "C_TradeInfo" },
	},
	{
		id = "actions",
		why = "an action on the character",
		names = { "CastSpellByName", "UseAction", "C_Container.UseContainerItem", "DeleteCursorItem" },
		namespaces = { "C_Macro" },
	},
	{
		id = "settings",
		why = "client settings and debug commands",
		names = {
			"C_CVar.SetCVar",
			"C_CVar.SetCVarBitfield",
			"C_CVar.SetTempCVar",
			"C_CVar.RegisterCVar",
			"C_CVar.RemoveTempCVar",
			"C_CVar.ResetTestCVars",
			"ConsoleExec",
		},
		namespaces = { "C_Debug" },
	},
	{
		id = "addons",
		why = "changes what loads",
		names = { "C_AddOns.EnableAddOn", "C_AddOns.DisableAddOn", "C_AddOns.LoadAddOn" },
	},
	{
		id = "social",
		why = "social actions and other people's names",
		namespaces = { "C_GuildInfo", "C_PartyInfo", "C_FriendList", "C_BattleNet" },
		prefixes = { "BN" },
	},
	{
		id = "timer",
		why = "code that runs after the probe ends escapes the timing and the pcall",
		namespaces = { "C_Timer" },
	},
	{
		id = "session",
		why = "reload and screenshot exist only as action menu buttons",
		names = { "C_UI.Reload", "Logout", "Quit", "ForceQuit", "Screenshot" },
	},
}
