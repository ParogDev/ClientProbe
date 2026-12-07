-- The action menu: the only side effects ClientProbe has. Each action is built into this file with its own
-- label, argument check and guard. The queue can request one by name with arguments; it cannot define one,
-- change a label or chain two. Nothing here runs unless the player clicks a button (Actions.perform is called
-- only from the panel's OnClick).
local _, ns = ...

local Actions = {}
ns.Actions = Actions

-- The one CVar the secret test mode button writes. No other name ever reaches SetCVar.
local SECRET_CVAR = "addonChatRestrictionsForced"
Actions.SECRET_CVAR = SECRET_CVAR

-- open-panel: a fixed list of Blizzard toggle functions, looked up by these constant names at click time.
-- The order is the order of the list in LLM.md. Each passed the taint check (docs/client-probe-spec.md).
Actions.PANELS = {
	character = { label = "Open the Character panel", fn = "ToggleCharacter", arg = "PaperDollFrame" },
	bags = { label = "Open all bags", fn = "ToggleAllBags" },
	map = { label = "Open the World Map", fn = "ToggleWorldMap" },
	friends = { label = "Open the Friends list", fn = "ToggleFriendsFrame" },
	quests = { label = "Open the Quest Log", fn = "ToggleQuestLog" },
	professions = { label = "Open the Professions book", fn = "ToggleProfessionsBook" },
	guild = { label = "Open the Guild panel", fn = "ToggleGuildFrame" },
	achievements = { label = "Open the Achievements panel", fn = "ToggleAchievementFrame" },
}
Actions.PANEL_ORDER = { "character", "bags", "map", "friends", "quests", "professions", "guild", "achievements" }

-- The client refused the CVar write this session: the button then shows the /console line instead.
Actions.cvarRefused = false

local function consoleLine(on)
	return "/console " .. SECRET_CVAR .. " " .. (on and "1" or "0")
end
Actions.consoleLine = consoleLine

function Actions.secretOn()
	local ok, v = pcall(C_CVar.GetCVar, SECRET_CVAR)
	return ok and v == "1"
end

local function inCombat()
	return InCombatLockdown() == true
end

local function noArgs(args)
	if next(args) ~= nil then
		return nil, "takes no arguments"
	end
	return {}
end

-- name -> { check(args) -> clean args or nil, why; label(args, ctx); combat (disabled in combat); run(args) }
local DEFS = {}
Actions.DEFS = DEFS

DEFS.reload = {
	combat = true,
	check = noArgs,
	label = function(_, ctx)
		return ctx.unsaved and "Save results (reloads the UI)" or "Reload the UI"
	end,
	run = function()
		C_UI.Reload()
	end,
}

DEFS["secret-test"] = {
	check = function(args)
		for k in pairs(args) do
			if k ~= "on" then
				return nil, "takes only on (true or false)"
			end
		end
		if type(args.on) ~= "boolean" then
			return nil, "needs on = true or false"
		end
		return { on = args.on }
	end,
	label = function(args)
		return args.on and "Turn secret test mode on" or "Turn secret test mode off"
	end,
	-- Already in the asked state: nothing to do, so no button to press.
	idle = function(args, ctx)
		return ctx.secretOn == args.on
	end,
	run = function(args)
		local value = args.on and "1" or "0"
		local ok, err = pcall(C_CVar.SetCVar, SECRET_CVAR, value)
		local now = Actions.secretOn()
		Actions.cvarRefused = now ~= args.on
		if now ~= args.on then
			local why = ok and "the value did not change" or ns.Serialize.cut(tostring(err), 200)
			return ("The client refused the setting (%s). Type %s instead."):format(why, consoleLine(args.on))
		end
		return args.on and "Secret test mode is on. Probes now see what they would in an instance."
			or "Secret test mode is off."
	end,
}

DEFS.screenshot = {
	check = noArgs,
	label = function()
		return "Take a screenshot"
	end,
	run = function()
		Screenshot()
		return "Screenshot taken. It is in the game's Screenshots folder."
	end,
}

DEFS["open-panel"] = {
	combat = true,
	check = function(args)
		for k in pairs(args) do
			if k ~= "panel" then
				return nil, "takes only panel"
			end
		end
		if type(args.panel) ~= "string" or not Actions.PANELS[args.panel] then
			return nil, "panel must be one of " .. table.concat(Actions.PANEL_ORDER, ", ")
		end
		return { panel = args.panel }
	end,
	label = function(args)
		return Actions.PANELS[args.panel].label
	end,
	run = function(args)
		local p = Actions.PANELS[args.panel]
		local fn = _G[p.fn]
		if type(fn) ~= "function" then
			return p.fn .. " is not in this client, so the panel cannot open."
		end
		if p.arg then
			fn(p.arg)
		else
			fn()
		end
	end,
}

-- Checks one request from the queue. Returns the clean args, or nil and a sentence naming the broken rule.
function Actions.validate(request)
	if type(request) ~= "table" or type(request.action) ~= "string" then
		return nil, "the request names no action"
	end
	local def = DEFS[request.action]
	if not def then
		local name = ns.Serialize.cut(request.action, 40)
		return nil, ("%s is not an action ClientProbe has"):format(ns.PanelModel.text(name))
	end
	local args, why = def.check(type(request.args) == "table" and request.args or {})
	if not args then
		return nil, request.action .. " " .. why
	end
	return args
end

-- What one button shows. ctx: { inCombat, secretOn, unsaved (results in memory), locked (queue not approved) }.
-- Returns { name, args, label, enabled, note }.
local function button(name, args, ctx)
	local def = DEFS[name]
	local b = { name = name, args = args, label = def.label(args, ctx), enabled = true }
	if ctx.locked then
		b.enabled, b.note = false, "Available after you click Run."
	elseif name == "reload" and ctx.running then
		-- A reload now would save a half-finished run.
		b.enabled, b.note = false, "Wait for the run to finish, or click Stop."
	elseif def.idle and def.idle(args, ctx) then
		b.enabled, b.note = false, "Already " .. (args.on and "on" or "off") .. "."
	elseif def.combat and ctx.inCombat then
		b.enabled, b.note = false, "Not in combat."
	end
	return b
end
Actions.button = button

-- The buttons that are always on the panel: reload, secret test mode (toggles), screenshot.
function Actions.fixed(ctx)
	local secret = button(
		"secret-test",
		{ on = not ctx.secretOn },
		{ inCombat = ctx.inCombat, secretOn = ctx.secretOn }
	)
	if Actions.cvarRefused then
		secret.note = "The client refused the setting. Type " .. consoleLine(not ctx.secretOn) .. " instead."
	end
	return {
		button("reload", {}, ctx),
		secret,
		button("screenshot", {}, ctx),
	}
end

-- One row per action request in the queue: a button, or a refusal line when the request breaks a rule.
-- state is the queue state; requests become clickable once the queue is approved (or ran unchanged).
function Actions.requestRows(state, q, ctx)
	local rows = {}
	if not q or state == "discarded" or state == "refused" then
		return rows
	end
	local rctx = {
		inCombat = ctx.inCombat,
		secretOn = ctx.secretOn,
		unsaved = ctx.unsaved,
		running = ctx.running,
		locked = state == "awaiting-click",
	}
	for i, a in ipairs(q.actions or {}) do
		local reason = a.reason and ('"' .. ns.PanelModel.text(a.reason) .. '"') or nil
		local args, why = Actions.validate(a)
		local row
		if args then
			row = button(a.action, args, rctx)
			row.fromRequest = true
			if row.name == "secret-test" and Actions.cvarRefused then
				row.note = "Type " .. consoleLine(args.on) .. " instead."
			end
		else
			row = { refused = true, note = "Request " .. i .. " refused: " .. why .. "." }
		end
		row.reason = reason
		rows[i] = row
	end
	return rows
end

-- The click. The panel may be stale, so every guard is checked again against ctx, the state now (Core's
-- view().actions with live combat and CVar values). fromRequest marks a button that a queue request made:
-- it runs only while that queue is approved. Returns the sentence to show, or nil when the action has
-- nothing to say (reload, open-panel).
function Actions.perform(name, args, ctx, fromRequest)
	local def = DEFS[name]
	if not def then
		return "Unknown action."
	end
	local clean, why = def.check(args or {})
	if not clean then
		return "Refused: " .. name .. " " .. why .. "."
	end
	ctx = ctx or {}
	if fromRequest and (not ctx.q or ctx.state == "discarded" or ctx.state == "refused") then
		return "That request belongs to a queue that is no longer active."
	end
	local now = {
		inCombat = inCombat(),
		secretOn = Actions.secretOn(),
		unsaved = ctx.unsaved,
		running = ctx.running,
		locked = fromRequest and ctx.state == "awaiting-click",
	}
	local b = button(name, clean, now)
	if not b.enabled then
		return "Not now: " .. b.note
	end
	return def.run(clean)
end
