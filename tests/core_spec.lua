local mock = require("tests.wow_mock")

local EXAMPLE = {
	format = 1,
	id = "q-2026-12-07-01",
	note = "Checking what the client knows about Linen Cloth and your bags.",
	ack = { "q-2026-12-06-04" },
	preload = { items = { 2589 } },
	probes = {
		{ id = "build", label = "Client build and interface number", code = [[return GetBuildInfo()]] },
		{ id = "linen", label = "Item info for Linen Cloth", code = [[return C_Item.GetItemInfo(2589)]] },
		{
			id = "free-slots",
			label = "Free bag slots per bag",
			code = [[
				local out = {}
				for bag = 0, 4 do
					out[bag] = C_Container.GetContainerNumFreeSlots(bag)
				end
				return out
			]],
		},
		{ id = "hp", label = "Player health", code = [[return UnitHealth("player"), UnitHealthMax("player")]] },
	},
	actions = { { action = "screenshot", reason = "So I can see the bag layout." } },
}

local function boot(queue, saved)
	local ns = mock.load(queue)
	_G.ClientProbeDB = saved
	mock.fire("ADDON_LOADED", "ClientProbe")
	mock.fire("PLAYER_LOGIN")
	mock.fire("PLAYER_ENTERING_WORLD")
	return ns
end

describe("core", function()
	it("waits for the click on a new queue, then runs it one probe per frame", function()
		local ns = boot(EXAMPLE, { runs = { { queueId = "q-2026-12-06-04", bytes = 10 } } })
		assert.are.equal("awaiting-click", ns.queueState.state)
		assert.are.equal(0, #ns.db.runs) -- acked run removed
		assert.is_nil(mock.coreFrame()._OnUpdate)

		ns.slash("run")
		assert.is_true(mock.frames_until_idle())
		local run = ns.db.runs[1]
		assert.are.equal("q-2026-12-07-01", run.queueId)
		assert.are.equal("clicked", run.approval)
		assert.are.equal(ns.queueState.fingerprint, run.fingerprint)
		assert.are.same({ ok = 4, error = 0, secret = 0, blocked = 0, skipped = 0 }, run.counts)
		assert.are.same({ "1.60.1", "70938", "Dec 1 2026", 16001 }, run.probes[1].values)
		assert.are.same({ [0] = 1, 2, 3, 4, 5 }, run.probes[3].values[1])
		assert.are.same({ 100, 120 }, run.probes[4].values)
		assert.is_true(run.redacted)
		assert.are.equal("done", ns.queueState.state)
		assert.is_string(run.finishedAt)
		assert.are.equal(ns.db.approved.text, ns.queueState.text)
	end)

	it("runs an unchanged approved queue without a click, unless always-ask is on", function()
		local text = mock.load(EXAMPLE).QueueFile.canonical(mock.load(EXAMPLE).QueueFile.check(EXAMPLE))
		local ns = boot(EXAMPLE, { approved = { text = text } })
		assert.are.equal("running", ns.queueState.state)
		assert.is_true(mock.frames_until_idle())
		assert.are.equal("unchanged", ns.db.runs[1].approval)

		ns = boot(EXAMPLE, { approved = { text = text }, settings = { alwaysAsk = true } })
		assert.are.equal("awaiting-click", ns.queueState.state)
	end)

	it("refuses a broken queue and records why", function()
		local ns = boot(nil)
		assert.are.equal("refused", ns.queueState.state)
		assert.are.equal("queue file did not load", ns.db.refused.reason)
		ns = boot({ format = 2, id = "q-x", probes = {} })
		assert.are.equal("q-x", ns.db.refused.queueId)
		assert.are.equal("refused", ns.db.selftest.queue.state)
	end)

	it("treats the shipped empty queue as nothing to do", function()
		local ns = mock.load()
		assert(loadfile("Queue.lua"))("ClientProbe", ns)
		_G.ClientProbeDB = nil
		mock.fire("ADDON_LOADED", "ClientProbe")
		assert.are.equal("none", ns.queueState.state)
	end)

	it("discards without running", function()
		local ns = boot(EXAMPLE)
		ns.slash("discard")
		assert.are.equal("discarded", ns.queueState.state)
		assert.are.equal(0, #ns.db.runs)
	end)

	it("marks the probes left as skipped on stop", function()
		local ns = boot(EXAMPLE)
		ns.slash("run")
		ns.slash("stop")
		assert.is_true(mock.frames_until_idle())
		assert.are.equal(4, ns.db.runs[1].counts.skipped)
	end)

	it("keeps a row and a count for a probe whose result throws when stored", function()
		local q = {
			format = 1,
			id = "q-throw",
			probes = {
				{
					id = "bad",
					label = "throwing tostring",
					code = "error(setmetatable({}, { __tostring = function() error('boom') end }))",
				},
				{ id = "after", label = "next probe", code = "return 1" },
			},
		}
		local ns = boot(q)
		ns.slash("run")
		assert.is_true(mock.frames_until_idle())
		local run = ns.db.runs[1]
		assert.are.equal("error", run.probes[1].status)
		assert.are.equal("ok", run.probes[2].status)
		assert.are.equal(1, run.counts.error)
	end)

	it("keeps at most 5 runs and drops the oldest", function()
		local ns = mock.load()
		local db = ns.initDB({})
		for i = 1, 7 do
			db.runs[i] = { queueId = "q" .. i, bytes = 10 }
		end
		ns.pruneRuns(db)
		assert.are.equal(5, #db.runs)
		assert.are.equal("q3", db.runs[1].queueId)
		db.runs = { { queueId = "a", bytes = 900000 }, { queueId = "b", bytes = 900000 } }
		ns.pruneRuns(db)
		assert.are.equal("b", db.runs[1].queueId)
	end)

	it("writes the selftest at login with version, queue and sandbox", function()
		local ns = boot(EXAMPLE)
		local st = ns.db.selftest
		assert.are.equal(ns.VERSION, st.version)
		assert.are.equal("q-2026-12-07-01", st.queue.id)
		assert.are.equal("awaiting-click", st.queue.state)
		assert.is_true(st.sandbox.loadstring)
		assert.is_true(st.sandbox.allowed > 1000)
		assert.is_true(st.bugGrabber)
		assert.is_true(st.redaction)
	end)

	it("escapes | in queue text it shows", function()
		local q = {
			format = 1,
			id = "q-pipe",
			probes = { { id = "a", label = "|cffff0000red|r", code = "return 1" } },
		}
		local ns = boot(q)
		mock.chat = {}
		ns.slash("show")
		local found = false
		for _, line in ipairs(mock.chat) do
			if line:find("||cffff0000red||r", 1, true) then
				found = true
			end
		end
		assert.is_true(found)
	end)
end)
