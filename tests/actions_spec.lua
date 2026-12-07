local mock = require("tests.wow_mock")

local ONE = { { id = "a", label = "one", code = "return 1" } }

local function queue(actions, probes)
	return { format = 1, id = "q-actions", probes = probes or ONE, actions = actions }
end

local function boot(q, saved)
	local ns = mock.load(q)
	_G.ClientProbeDB = saved
	mock.fire("ADDON_LOADED", "ClientProbe")
	mock.fire("PLAYER_LOGIN")
	mock.fire("PLAYER_ENTERING_WORLD")
	return ns
end

local function labels(list)
	local out = {}
	for i, b in ipairs(list) do
		out[i] = b.label or ("refused: " .. b.note)
	end
	return out
end

describe("action argument validation", function()
	local A
	before_each(function()
		A = mock.load().Actions
	end)

	it("accepts each action with its arguments", function()
		assert.are.same({}, A.validate({ action = "reload" }))
		assert.are.same({}, A.validate({ action = "screenshot", args = {} }))
		assert.are.same({ on = true }, A.validate({ action = "secret-test", args = { on = true } }))
		assert.are.same({ on = false }, A.validate({ action = "secret-test", args = { on = false } }))
		for _, p in ipairs(A.PANEL_ORDER) do
			assert.are.same({ panel = p }, A.validate({ action = "open-panel", args = { panel = p } }))
		end
	end)

	it("refuses unknown actions and names them", function()
		local args, why = A.validate({ action = "cast", args = {} })
		assert.is_nil(args)
		assert.are.equal("cast is not an action ClientProbe has", why)
		local _, pipe = A.validate({ action = "|cffff0000x" })
		assert.truthy(pipe:find("||cff", 1, true)) -- shown as text, never as a colour
	end)

	it("refuses a queue whose action name is longer than 40 characters", function()
		local Q = mock.load().QueueFile
		local base = { format = 1, id = "q", probes = {} }
		base.actions = { { action = string.rep("a", 41) } }
		assert.is_nil((Q.check(base)))
		base.actions = { { action = string.rep("a", 40) } }
		assert.is_table((Q.check(base)))
	end)

	it("refuses arguments an action does not take", function()
		assert.is_nil((A.validate({ action = "reload", args = { now = true } })))
		assert.is_nil((A.validate({ action = "screenshot", args = { file = "x" } })))
		assert.is_nil((A.validate({ action = "secret-test", args = { on = true, cvar = "taintLog" } })))
		assert.is_nil((A.validate({ action = "open-panel", args = { panel = "bags", fn = "RunScript" } })))
	end)

	it("needs on as a boolean for secret test mode", function()
		local _, why = A.validate({ action = "secret-test" })
		assert.are.equal("secret-test needs on = true or false", why)
		assert.is_nil((A.validate({ action = "secret-test", args = { on = "1" } })))
		assert.is_nil((A.validate({ action = "secret-test", args = { on = 1 } })))
	end)

	it("opens only panels from the fixed list", function()
		for _, name in ipairs({ "spellbook", "GameMenuFrame", "ToggleGameMenu", "", "__index" }) do
			local args, why = A.validate({ action = "open-panel", args = { panel = name } })
			assert.is_nil(args)
			assert.truthy(why:find("panel must be one of character", 1, true))
		end
	end)
end)

describe("action requests to buttons", function()
	it("lists the fixed buttons with labels from the addon", function()
		local A = mock.load().Actions
		assert.are.same(
			{ "Reload the UI", "Turn secret test mode on", "Take a screenshot" },
			labels(A.fixed({ secretOn = false }))
		)
		assert.are.same(
			{ "Save results (reloads the UI)", "Turn secret test mode off", "Take a screenshot" },
			labels(A.fixed({ secretOn = true, unsaved = true }))
		)
	end)

	it("disables reload and open-panel in combat, not screenshot", function()
		local A = mock.load().Actions
		local fixed = A.fixed({ inCombat = true })
		assert.is_false(fixed[1].enabled)
		assert.is_true(fixed[2].enabled)
		assert.is_true(fixed[3].enabled)
		local rows = A.requestRows(
			"done",
			{ actions = { { action = "open-panel", args = { panel = "map" } } } },
			{ inCombat = true }
		)
		assert.is_false(rows[1].enabled)
		assert.are.equal("Not in combat.", rows[1].note)
	end)

	it("maps each request to one button whose label the queue cannot set", function()
		local A = mock.load().Actions
		local q = {
			actions = {
				{ action = "screenshot", reason = "So I can see |Htexture|h the bags." },
				{ action = "open-panel", args = { panel = "character" } },
				{ action = "secret-test", args = { on = true }, reason = "test in town" },
				{ action = "delete-everything" },
			},
		}
		local rows = A.requestRows("done", q, { secretOn = false })
		assert.are.same({
			"Take a screenshot",
			"Open the Character panel",
			"Turn secret test mode on",
			"refused: Request 4 refused: delete-everything is not an action ClientProbe has.",
		}, labels(rows))
		assert.are.equal('"So I can see ||Htexture||h the bags."', rows[1].reason)
		assert.are.same({ panel = "character" }, rows[2].args)
		assert.is_true(rows[1].enabled and rows[2].enabled and rows[3].enabled)
	end)

	it("keeps request buttons locked until the queue is approved", function()
		local A = mock.load().Actions
		local q = { actions = { { action = "screenshot" } } }
		local rows = A.requestRows("awaiting-click", q, {})
		assert.is_false(rows[1].enabled)
		assert.are.equal("Available after you click Run.", rows[1].note)
		assert.are.same({}, A.requestRows("discarded", q, {}))
		assert.are.same({}, A.requestRows("refused", q, {}))
	end)

	it("disables a secret test request that is already in that state", function()
		local A = mock.load().Actions
		local rows = A.requestRows("done", { actions = { { action = "secret-test", args = { on = true } } } }, {
			secretOn = true,
		})
		assert.is_false(rows[1].enabled)
		assert.are.equal("Already on.", rows[1].note)
	end)
end)

describe("action clicks", function()
	it("never runs a request by itself", function()
		local ns = boot(queue({ { action = "screenshot" }, { action = "reload" } }))
		assert.are.equal("awaiting-click", ns.queueState.state)
		ns.approve()
		assert.is_true(mock.frames_until_idle())
		assert.are.same({}, mock.calls)
	end)

	it("does one thing per click", function()
		local ns = boot(queue({}))
		ns.action("screenshot", {})
		assert.are.same({ "Screenshot" }, mock.calls)
		ns.action("reload", {})
		assert.are.same({ "Screenshot", "Reload" }, mock.calls)
		ns.action("open-panel", { panel = "character" })
		assert.are.equal("ToggleCharacter PaperDollFrame", mock.calls[3])
	end)

	it("writes only the one CVar and reads it back", function()
		local ns = boot(queue({}))
		ns.action("secret-test", { on = true })
		assert.are.same({ "SetCVar addonChatRestrictionsForced 1" }, mock.calls)
		assert.is_true(ns.Actions.secretOn())
		assert.is_false(ns.Actions.cvarRefused)
		ns.action("secret-test", { on = false, cvar = "taintLog" })
		assert.are.equal(1, #mock.calls)
	end)

	it("shows the /console line when the client refuses the write", function()
		local ns = boot(queue({}))
		mock.cvarLocked = true
		local line = ns.action("secret-test", { on = true })
		assert.truthy(line:find("/console addonChatRestrictionsForced 1", 1, true))
		assert.is_true(ns.Actions.cvarRefused)
		assert.truthy(ns.Actions.fixed({ secretOn = false })[2].note:find("/console", 1, true))
	end)

	it("refuses reload and open-panel in combat at click time", function()
		local ns = boot(queue({}))
		mock.combat = true
		ns.action("reload", {})
		ns.action("open-panel", { panel = "character" })
		assert.are.same({}, mock.calls)
		ns.action("screenshot", {})
		assert.are.same({ "Screenshot" }, mock.calls)
	end)

	it("re-checks the queue state at click time for a request button", function()
		local ns = boot(queue({ { action = "screenshot" } }))
		assert.are.equal("awaiting-click", ns.queueState.state)
		local line = ns.action("screenshot", {}, true) -- a stale, enabled request button
		assert.are.equal("Not now: Available after you click Run.", line)
		ns.discard()
		line = ns.action("screenshot", {}, true)
		assert.are.equal("That request belongs to a queue that is no longer active.", line)
		assert.are.same({}, mock.calls)
		ns.action("screenshot", {}) -- the fixed button still works
		assert.are.same({ "Screenshot" }, mock.calls)
	end)

	it("keeps reload off while a run is in progress", function()
		local ns = boot(queue({}))
		ns.approve()
		assert.are.equal("running", ns.queueState.state)
		assert.are.equal("Not now: Wait for the run to finish, or click Stop.", ns.action("reload", {}))
		assert.are.same({}, mock.calls)
	end)

	it("refuses a secret test click that is already in that state", function()
		local ns = boot(queue({}))
		mock.cvars.addonChatRestrictionsForced = "1"
		assert.are.equal("Not now: Already on.", ns.action("secret-test", { on = true }))
		assert.are.same({}, mock.calls)
	end)

	it("clears the refusal note once a later write works", function()
		local ns = boot(queue({}))
		mock.cvarLocked = true
		ns.action("secret-test", { on = true })
		assert.is_true(ns.Actions.cvarRefused)
		mock.cvarLocked = false
		ns.action("secret-test", { on = true })
		assert.is_false(ns.Actions.cvarRefused)
	end)

	it("names a panel function the client lacks", function()
		local ns = boot(queue({}))
		local line = ns.action("open-panel", { panel = "bags" })
		assert.are.equal("ToggleAllBags is not in this client, so the panel cannot open.", line)
	end)

	it("refreshes the panel on combat and on the secret CVar", function()
		local ns = boot(queue({}))
		mock.panel.shown = true
		local before = mock.panel.refreshes
		mock.fire("PLAYER_REGEN_DISABLED")
		mock.fire("CVAR_UPDATE", "addonChatRestrictionsForced")
		mock.fire("CVAR_UPDATE", "someOtherCVar")
		assert.are.equal(before + 2, mock.panel.refreshes)
		assert.is_table(ns.view().actions)
	end)
end)
