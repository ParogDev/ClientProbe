local mock = require("tests.wow_mock")

local function queue(probes, extra)
	local q = { format = 1, id = "q-panel", probes = probes or {} }
	for k, v in pairs(extra or {}) do
		q[k] = v
	end
	return q
end

local ONE = { { id = "a", label = "one", code = "return 1" } }

local function boot(q, saved)
	local ns = mock.load(q)
	_G.ClientProbeDB = saved
	mock.fire("ADDON_LOADED", "ClientProbe")
	mock.fire("PLAYER_LOGIN")
	mock.fire("PLAYER_ENTERING_WORLD")
	return ns
end

local function has(list, text)
	for _, l in ipairs(list) do
		if l:find(text, 1, true) then
			return true
		end
	end
	return false
end

describe("panel status line", function()
	local M
	before_each(function()
		M = mock.load().PanelModel
	end)

	it("says each state in one sentence", function()
		assert.are.equal(
			"No questions queued. New questions arrive at the next reload.",
			M.statusLine({ state = "none", savedRuns = 0 })
		)
		assert.are.equal(
			"Last results are saved. New questions arrive at the next reload.",
			M.statusLine({ state = "none", savedRuns = 2 })
		)
		assert.are.equal(
			"3 new probes are waiting for you to review.",
			M.statusLine({ state = "awaiting-click", probes = 3 })
		)
		assert.are.equal(
			"1 new probe is waiting for you to review.",
			M.statusLine({ state = "awaiting-click", probes = 1 })
		)
		assert.are.equal("Running probe 7 of 23.", M.statusLine({ state = "running", index = 7, total = 23 }))
		assert.are.equal(
			"Results are in memory. They reach disk at the next reload or logout.",
			M.statusLine({ state = "done" })
		)
		assert.matches("^Queue discarded%. Nothing ran%.", M.statusLine({ state = "discarded" }))
		assert.matches("^The queue was refused%.", M.statusLine({ state = "refused" }))
	end)

	it("follows the queue through a session", function()
		local ns = boot(queue(ONE))
		local line = function()
			return M.statusLine(ns.view().status)
		end
		assert.are.equal("1 new probe is waiting for you to review.", line())
		ns.approve()
		assert.are.equal("Running probe 1 of 1.", line())
		assert.is_true(mock.frames_until_idle())
		assert.are.equal("Results are in memory. They reach disk at the next reload or logout.", line())

		-- Next session, nothing queued, the run is on disk.
		ns = boot(queue({}), ns.db)
		assert.are.equal("Last results are saved. New questions arrive at the next reload.", line())
	end)
end)

describe("panel problems", function()
	it("names a missing BugGrabber", function()
		local M = mock.load().PanelModel
		assert.are.same(
			{ "BugGrabber is not installed. Lua errors from this addon will not be recorded." },
			M.problems({ bugGrabber = false })
		)
		assert.are.same({}, M.problems({ bugGrabber = true }))
	end)

	it("names a queue file that did not load", function()
		local ns = boot(nil)
		local p = ns.PanelModel.problems(ns.view().problems)
		assert.are.same({ "Queue.lua did not load. Look for a syntax error in BugSack." }, p)
	end)

	it("names a refused format in the File formats sentence", function()
		local ns = boot({ format = 2, id = "q-x", probes = {} })
		local p = ns.PanelModel.problems(ns.view().problems)
		assert.are.same({ "Queue.lua uses format 2. This ClientProbe understands format 1. Update the addon." }, p)
	end)

	it("names any other refusal with its rule", function()
		local ns = boot({ format = 1, id = "bad id!", probes = {} })
		local p = ns.PanelModel.problems(ns.view().problems)
		assert.is_true(has(p, "Queue.lua was refused: id must be"))
	end)

	it("counts secret probes", function()
		local q = queue({
			{ id = "s1", label = "secret one", code = "return UnitHealth('player')" },
			{ id = "s2", label = "secret two", code = "return UnitHealth('player')" },
			{ id = "ok", label = "plain", code = "return 1" },
		})
		local ns = boot(q)
		_G.UnitHealth = function()
			return mock.secret("hp")
		end
		ns.Sandbox.build(_G)
		ns.approve()
		assert.is_true(mock.frames_until_idle())
		local p = ns.PanelModel.problems(ns.view().problems)
		assert.is_true(
			has(p, "2 probes returned secret values. You are in an instance or encounter, or test mode is on.")
		)
	end)

	it("names an item that was not cached", function()
		local ns = boot(queue(ONE, { preload = { items = { 2589 } } }))
		_G.C_Item.RequestLoadItemDataByID = function() end -- the server never answers
		ns.approve()
		assert.is_true(mock.frames_until_idle())
		local p = ns.PanelModel.problems(ns.view().problems)
		assert.is_true(has(p, "Item 2589 was not cached after 5 s. Its probe may return nil."))
	end)

	it("names the run cap and the skipped probes", function()
		local probes = {}
		for i = 1, 20 do
			probes[i] = {
				id = "big" .. i,
				label = "big " .. i,
				code = "local t = {} for i = 1, 100 do t[i] = string.rep('x', 2000) end return t",
			}
		end
		local ns = boot(queue(probes))
		ns.approve()
		assert.is_true(mock.frames_until_idle())
		local run = ns.db.runs[1]
		assert.is_true(run.counts.skipped > 0)
		local p = ns.PanelModel.problems(ns.view().problems)
		assert.is_true(has(p, ("Results reached 256 KiB. %d probes were skipped."):format(run.counts.skipped)))
	end)

	it("names an internal error with where it happened", function()
		local M = mock.load().PanelModel
		local p = M.problems({ bugGrabber = true, lastError = { where = "run", error = "boom |r" } })
		assert.are.same({ "Internal error in run: boom ||r" }, p)
	end)
end)

describe("panel text", function()
	local M
	before_each(function()
		M = mock.load().PanelModel
	end)

	it("doubles | and writes control bytes out", function()
		assert.are.equal("||cffff0000red||r\\10x", M.text("|cffff0000red|r\nx"))
		assert.are.equal("a\n    b ||T", M.code("a\n\tb |T"))
		assert.are.equal("\\0", M.code("\0"))
	end)

	it("lists the full code of every probe in review mode", function()
		local q = queue({ { id = "a", label = "|Hlink|h", code = "local x = 1\nreturn x" } })
		local rows = M.rows("awaiting-click", q, nil)
		assert.are.equal(1, #rows)
		assert.is_true(rows[1].review)
		assert.are.equal("local x = 1\nreturn x", rows[1].body)
		assert.is_truthy(rows[1].title:find("||Hlink||h", 1, true))
	end)

	it("shows run rows, with the probes not reached as waiting", function()
		local q = queue({ { id = "a", label = "A", code = "" }, { id = "b", label = "B", code = "" } })
		local run =
			{ queueId = "q-panel", probes = { { id = "a", label = "A", status = "ok", n = 1, values = { 1 } } } }
		local rows = M.rows("running", q, run)
		assert.are.equal(2, #rows)
		assert.are.equal("ok", rows[1].status)
		assert.is_nil(rows[2].status)
	end)

	it("expands a result to values, error and log, without a raw |", function()
		local d = M.detail({
			status = "ok",
			n = 3,
			values = { "a|b", { __t = "nil" }, { x = { __t = "secret", why = "in instance or encounter" }, [1] = 5 } },
			log = { "hi |cff" },
			ms = 0.5,
		})
		assert.is_truthy(d:find('Value 1: "a||b"', 1, true))
		assert.is_truthy(d:find("Value 2: <nil>", 1, true))
		assert.is_truthy(d:find("Value 3: { [1] = 5, x = <secret: in instance or encounter> }", 1, true))
		assert.is_truthy(d:find("print: hi ||cff", 1, true))
		assert.is_truthy(M.detail({ status = "error", n = 0, values = {}, error = "x" }):find("Error: x", 1, true))
	end)

	it("flags a slow probe", function()
		assert.is_truthy(M.statusTag("ok", 80):find("slow 80 ms", 1, true))
		assert.is_nil(M.statusTag("ok", 3):find("slow", 1, true))
	end)

	it("writes the header and the last run line", function()
		assert.are.equal("ClientProbe 0.2.0   queue q-1   fingerprint 0badf00d", M.header("0.2.0", "q-1", "0badf00d"))
		local line = M.lastRunLine({
			queueId = "q-1",
			finishedAt = "2026-12-07 20:14:03",
			counts = { ok = 3, error = 0, secret = 1, blocked = 0, skipped = 0 },
			slowest = { id = "free-slots", ms = 0.21 },
		})
		assert.are.equal(
			"Last run q-1 at 2026-12-07 20:14:03: 3 ok, 0 error, 1 secret, 0 blocked, 0 skipped. Slowest: free-slots, 0.21 ms.",
			line
		)
	end)
end)

describe("panel actions", function()
	it("cannot run a changed queue without the click", function()
		local ns = boot(queue(ONE))
		assert.is_true(mock.panel.shown) -- opened at login for review
		for _ = 1, 20 do
			mock.fire("PLAYER_ENTERING_WORLD")
		end
		assert.is_true(mock.frames_until_idle())
		assert.are.equal(0, #ns.db.runs)
		assert.are.equal("awaiting-click", ns.queueState.state)
		ns.approve()
		assert.is_true(mock.frames_until_idle())
		assert.are.equal("clicked", ns.db.runs[1].approval)
	end)

	it("does not open at login when the setting is off", function()
		boot(queue(ONE), { settings = { openAtLogin = false } })
		assert.is_false(mock.panel.shown)
	end)

	it("toggles the panel on a bare /cprobe", function()
		local ns = boot(queue({}))
		assert.is_false(mock.panel.shown)
		ns.slash("")
		assert.is_true(mock.panel.shown)
	end)

	it("changes only known settings, only to booleans", function()
		local ns = boot(queue({}))
		ns.setSetting("alwaysAsk", true)
		ns.setSetting("redact", "no")
		ns.setSetting("evil", true)
		assert.is_true(ns.db.settings.alwaysAsk)
		assert.is_true(ns.db.settings.redact)
		assert.is_nil(ns.db.settings.evil)
	end)

	it("discards and clears", function()
		local ns = boot(queue(ONE), { runs = { { queueId = "old", bytes = 1 } } })
		ns.discard()
		assert.are.equal("discarded", ns.queueState.state)
		ns.clearResults()
		assert.are.equal(0, #ns.db.runs)
	end)
end)

describe("diagnostics", function()
	it("holds the selftest, settings and counts, no code or values, and is redacted", function()
		local ns = boot(queue({ { id = "who", label = "who", code = "return 'SECRETCODE', UnitName('player')" } }))
		ns.approve()
		assert.is_true(mock.frames_until_idle())
		ns.lastError = { where = "run", error = "Testchar broke it" }
		local text = ns.diagnosticsText()
		assert.is_truthy(text:find("selftest.version = " .. ns.VERSION, 1, true))
		assert.is_truthy(text:find("settings.redact = true", 1, true))
		assert.is_truthy(text:find("lastRun.counts.ok = 1", 1, true))
		assert.is_nil(text:find("SECRETCODE", 1, true))
		assert.is_nil(text:find("Testchar", 1, true))
		assert.is_truthy(text:find("<player> broke it", 1, true))
	end)
end)
