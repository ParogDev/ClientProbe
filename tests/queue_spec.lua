local mock = require("tests.wow_mock")

local ns, Q

local function queue(extra)
	local q = {
		format = 1,
		id = "q-1",
		probes = { { id = "build", label = "Client build", code = "return GetBuildInfo()" } },
	}
	for k, v in pairs(extra or {}) do
		q[k] = v
	end
	return q
end

describe("queue file", function()
	before_each(function()
		ns = mock.load()
		Q = ns.QueueFile
	end)

	it("refuses a queue without format", function()
		local q, reason = Q.check(queue({ format = false }))
		assert.is_nil(q)
		assert.are.equal("Queue.lua has no format field. This ClientProbe understands format 1.", reason)
	end)

	it("refuses a newer format with the update sentence", function()
		local _, reason = Q.check(queue({ format = 2 }))
		assert.are.equal("Queue.lua uses format 2. This ClientProbe understands format 1. Update the addon.", reason)
	end)

	it("refuses a queue that did not load", function()
		local _, reason = Q.check(nil)
		assert.are.equal("queue file did not load", reason)
	end)

	it("checks ids, labels, code size and probe count", function()
		assert.is_nil((Q.check(queue({ id = "bad id" }))))
		assert.is_nil((Q.check(queue({ id = string.rep("a", 65) }))))
		local dup = queue()
		dup.probes[2] = { id = "build", label = "again", code = "return 1" }
		assert.truthy(select(2, Q.check(dup)):find("used twice", 1, true))
		local long = queue()
		long.probes[1].label = string.rep("l", 81)
		assert.is_nil((Q.check(long)))
		local big = queue()
		big.probes[1].code = string.rep("x", 8193)
		assert.is_nil((Q.check(big)))
		local many = queue({ probes = {} })
		for i = 1, 51 do
			many.probes[i] = { id = "p" .. i, label = "p", code = "return 1" }
		end
		assert.truthy(select(2, Q.check(many)):find("51 entries", 1, true))
	end)

	it("checks delay, note, ack, preload and action requests", function()
		assert.is_nil((Q.check(queue({ delay = 31 }))))
		assert.is_nil((Q.check(queue({ note = "two\nlines" }))))
		assert.is_nil((Q.check(queue({ ack = { "ok", "not ok" } }))))
		assert.is_nil((Q.check(queue({ preload = { items = { "2589" } } }))))
		assert.is_nil((Q.check(queue({ actions = { { action = "screenshot", args = { nested = {} } } } }))))
		assert.is_table((Q.check(queue({ actions = { { action = "screenshot", reason = "see bags" } } }))))
	end)

	it("refuses long or malformed preload lists instead of throwing", function()
		local ids = {}
		for i = 1, 10000 do
			ids[i] = i
		end
		local q, reason = Q.check(queue({ preload = { items = ids } }))
		assert.is_nil(q)
		assert.truthy(reason:find("the most is 200", 1, true))
		assert.is_nil((Q.check(queue({ preload = { spells = { 1.5 } } }))))
		assert.is_nil((Q.check(queue({ preload = { items = { -3 } } }))))
		assert.are.same({ 2589 }, Q.check(queue({ preload = { items = { 2589 } } })).preload.items)
	end)

	it("refuses control bytes in text the player reads", function()
		local fake = queue()
		fake.probes[1].label = "Client build\n    return 1 -- looks like code"
		assert.is_nil((Q.check(fake)))
		local nul = queue()
		nul.probes[1].code = "return 1\0 os.exit()"
		assert.is_nil((Q.check(nul)))
		assert.is_nil((Q.check(queue({ actions = { { action = "screenshot", reason = "a\rb" } } }))))
		local ok = queue()
		ok.probes[1].code = "local x = 1\n\treturn x"
		assert.is_table((Q.check(ok)))
	end)

	it("caps the list of ignored fields", function()
		local q = queue()
		for i = 1, 80 do
			q["extra" .. i] = true
		end
		local checked = Q.check(q)
		assert.are.equal(51, #checked.ignoredFields)
		assert.are.equal("30 more", checked.ignoredFields[51])
	end)

	it("counts action arguments toward the queue size", function()
		local q = queue({ actions = { { action = "x", args = { big = string.rep("a", 131072) } } } })
		assert.truthy(select(2, Q.check(q)):find("128 KiB", 1, true))
	end)

	it("lists unknown fields instead of refusing", function()
		local q = Q.check(queue({ colour = "red", probes = { { id = "a", label = "a", code = "return 1", x = 1 } } }))
		assert.are.same({ "colour", "probes[1].x" }, q.ignoredFields)
	end)

	it("leaves id, note and ack out of the canonical text", function()
		local a = Q.canonical(Q.check(queue()))
		local b = Q.canonical(Q.check(queue({ id = "q-2", note = "again", ack = { "q-1" } })))
		assert.are.equal(a, b)
	end)

	it("changes the canonical text when code, a label or an action changes", function()
		local base = Q.canonical(Q.check(queue()))
		local code = queue()
		code.probes[1].code = "return GetBuildInfo() "
		assert.are_not.equal(base, Q.canonical(Q.check(code)))
		local action = queue({ actions = { { action = "screenshot" } } })
		assert.are_not.equal(base, Q.canonical(Q.check(action)))
		-- Length prefixes: moving text between label and code is a different queue.
		local x = queue()
		x.probes[1] = { id = "a", label = "ab", code = "c" }
		local y = queue()
		y.probes[1] = { id = "a", label = "a", code = "bc" }
		assert.are_not.equal(Q.canonical(Q.check(x)), Q.canonical(Q.check(y)))
	end)

	it("fingerprints with 32-bit FNV-1a", function()
		assert.are.equal("811c9dc5", Q.fingerprint(""))
		assert.are.equal("e40c292c", Q.fingerprint("a"))
		assert.are.equal("bf9cf968", Q.fingerprint("foobar"))
	end)
end)
