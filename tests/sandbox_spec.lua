local mock = require("tests.wow_mock")

local ns

local function probe(code)
	local run = {}
	run.env = ns.Sandbox.newEnv(run)
	return (ns.Sandbox.runProbe({ id = "t", label = "test", code = code }, run))
end

local function expectBlocked(code, name)
	local rec = probe(code)
	assert.are.equal("blocked", rec.status, code .. " -> " .. tostring(rec.error))
	assert.are.equal("blocked: " .. name .. " is not on the read allowlist", rec.error)
end

-- A name each row denies, as a probe would call it.
local function samples(row)
	local out = {}
	for _, n in ipairs(row.names or {}) do
		out[#out + 1] = n
	end
	for _, s in ipairs(row.namespaces or {}) do
		out[#out + 1] = s .. ".Anything"
	end
	for _, p in ipairs(row.prefixes or {}) do
		out[#out + 1] = p .. "GetInfo"
	end
	return out
end

describe("denylist", function()
	before_each(function()
		ns = mock.load()
	end)

	it("keeps every denied name out of the generated allowlist", function()
		for _, name in ipairs(ns.Allow) do
			assert.is_nil(ns.Sandbox.denied(name), name)
		end
	end)

	-- One test per row of the denylist in the spec. Each row is in Data/Deny.lua, which the sandbox and the
	-- generator share.
	mock.install()
	local rowsNs = {}
	assert(loadfile("Data/Deny.lua"))("ClientProbe", rowsNs)
	for _, row in ipairs(rowsNs.Deny) do
		it("blocks row " .. row.id .. " (" .. row.why .. ")", function()
			for _, name in ipairs(samples(row)) do
				assert.are.equal(row.id, ns.Sandbox.denied(name), name)
				expectBlocked("return " .. name .. "()", name)
			end
		end)
	end

	it("blocks FrameXML Lua functions and mixins (not in the C API list)", function()
		expectBlocked("return ToggleCharacter('PaperDollFrame')", "ToggleCharacter")
		expectBlocked("return ItemMixin.Create()", "ItemMixin.Create")
	end)

	it("never sends chat even when the real function exists", function()
		expectBlocked([[return C_ChatInfo.SendChatMessage("hi", "SAY")]], "C_ChatInfo.SendChatMessage")
	end)

	it("blocks a function of an allowed namespace that is not on the list", function()
		expectBlocked("return C_Item.PickupItem(2589)", "C_Item.PickupItem")
		expectBlocked("return C_Container.UseContainerItem(0, 1)", "C_Container.UseContainerItem")
	end)
end)

describe("sandbox", function()
	before_each(function()
		ns = mock.load()
	end)

	it("runs allowed globals and namespace functions", function()
		local rec = probe("return GetBuildInfo()")
		assert.are.equal("ok", rec.status)
		assert.are.same({ "1.60.1", "70938", "Dec 1 2026", 16001 }, rec.values)
		rec = probe("return C_Item.GetItemInfo(2589)")
		assert.are.equal("ok", rec.status)
		assert.are.equal("Item 2589", rec.values[1])
	end)

	it("hides _G, the addon and its SavedVariables", function()
		expectBlocked("return _G.print('x')", "_G.print")
		_G.ClientProbeDB = { secret = 1 }
		expectBlocked("return ClientProbeDB.secret()", "ClientProbeDB.secret")
		assert.is_nil(_G.ClientProbe) -- the namespace is not a global
		expectBlocked("return GetGlobalEnvironment().loadstring('return 1')", "GetGlobalEnvironment")
		expectBlocked("return UIParent:Hide()", "UIParent.Hide")
	end)

	it("hides getfenv, setfenv, loadstring and rawset", function()
		expectBlocked("return getfenv(1)", "getfenv")
		expectBlocked("return setfenv(1, {})", "setfenv")
		expectBlocked("return loadstring('return 1')", "loadstring")
		expectBlocked("return rawset({}, 1, 1)", "rawset")
		expectBlocked("return coroutine.create(print)", "coroutine.create")
	end)

	it("keeps writes to library copies inside the run", function()
		local realRep = string.rep
		assert.are.equal("ok", probe("string.rep = nil; math.floor = nil; return 1").status)
		assert.are.equal(realRep, string.rep)
		assert.is_function(math.floor)
	end)

	it("caps string.rep at 64 KiB", function()
		local rec = probe("return string.rep('x', 70000)")
		assert.are.equal("error", rec.status)
		assert.truthy(rec.error:find("64 KiB", 1, true))
		assert.are.equal("ok", probe("return #string.rep('x', 1000)").status)
	end)

	it("refuses writes to namespace proxies and Enum, and hides their metatables", function()
		assert.are.equal("error", probe("C_Item.GetItemInfo = print").status)
		assert.are.equal("error", probe("Enum.Foo = 1").status)
		assert.are.same({ false }, probe("return getmetatable(C_Item)").values)
		assert.are.equal("error", probe("setmetatable(C_Item, {})").status)
		assert.are.same({ { __t = "nil" } }, probe("return rawget(C_Item, 'GetItemInfo')").values)
	end)

	it("reads Enum as a copy", function()
		local rec = probe("Enum.ItemQuality.Poor = 9; return Enum.ItemQuality.Poor")
		assert.are.same({ 9 }, rec.values)
		assert.are.equal(0, _G.Enum.ItemQuality.Poor)
	end)

	it("reads global constants but not global tables", function()
		assert.are.same({ "Poor" }, probe("return ITEM_QUALITY0_DESC").values)
		assert.are.equal("blocked", probe("return UIParent.GetName()").status)
	end)

	it("captures print into the log, at most 20 lines", function()
		local rec = probe("for i = 1, 25 do print('line', i) end return true")
		assert.are.equal("line 1", rec.log[1])
		assert.are.equal(21, #rec.log)
		assert.are.equal("5 more lines not kept", rec.log[21])
		for _, line in ipairs(mock.chat) do
			assert.falsy(line:find("line 1", 1, true))
		end
	end)

	it("reports a compile error as error", function()
		local rec = probe("return (")
		assert.are.equal("error", rec.status)
		assert.truthy(rec.error:find("probe:t", 1, true))
	end)

	it("reports a runtime error as error", function()
		local rec = probe("local t = nil; return t.x")
		assert.are.equal("error", rec.status)
	end)

	it("notes a blocked call the probe caught itself", function()
		local rec = probe("local ok = pcall(C_ChatInfo.SendChatMessage, 'x'); return ok")
		assert.are.equal("ok", rec.status)
		assert.are.same({ false }, rec.values)
		assert.truthy(rec.problems[1]:find("C_ChatInfo.SendChatMessage", 1, true))
	end)

	it("blocks the escapes found in the security review", function()
		expectBlocked("return GetGlobalEnvironment()", "GetGlobalEnvironment")
		expectBlocked("return GetCurrentEnvironment()", "GetCurrentEnvironment")
		expectBlocked("return GetClickFrame('StaticPopup1Button1'):Click()", "GetClickFrame")
		expectBlocked("return GetFrameMetatable().__index", "GetFrameMetatable")
		expectBlocked("return C_AddOns.GetAddOnLocalTable('ClientProbe')", "C_AddOns.GetAddOnLocalTable")
		expectBlocked("return GetGuildRosterInfo(1)", "GetGuildRosterInfo")
		expectBlocked("return GetInboxText(1)", "GetInboxText")
		expectBlocked("return C_Discord.GetDiscordUserName()", "C_Discord.GetDiscordUserName")
		expectBlocked("return C_Commentator.GetOrCreateSeries(1, 2)", "C_Commentator.GetOrCreateSeries")
	end)

	it("never stores a secret that __tostring returns from an error object", function()
		local token = mock.secret("msg")
		_G.SneakyError = nil
		local run = {}
		run.env = ns.Sandbox.newEnv(run)
		rawset(run.env, "makeErr", function()
			return setmetatable({}, {
				__tostring = function()
					return token
				end,
			})
		end)
		local rec = ns.Sandbox.runProbe({ id = "t", label = "t", code = "error(makeErr())" }, run)
		assert.are.equal("secret", rec.status)
		assert.are.equal("secret error message", rec.error)
	end)

	it("cuts a long compile error", function()
		local rec = probe("return " .. string.rep("(", 3000))
		assert.are.equal("error", rec.status)
		assert.is_true(#rec.error <= 2048)
	end)

	it("reports a later real error as error, not blocked", function()
		local rec = probe("pcall(Screenshot); local t = nil; return t.x")
		assert.are.equal("error", rec.status)
	end)

	it("returns secret status for a secret value and for a secret error", function()
		_G.SecretThing = nil
		_G.UnitHealth = function()
			return mock.secret("hp")
		end
		local rec = probe("return UnitHealth('player'), 5")
		assert.are.equal("secret", rec.status)
		assert.are.same({ __t = "secret", why = "in instance or encounter" }, rec.values[1])
		assert.are.equal(5, rec.values[2])
		local token = mock.secret("err")
		_G.UnitHealthMax = function()
			error(token)
		end
		rec = probe("return UnitHealthMax('player')")
		assert.are.equal("secret", rec.status)
		assert.are.equal("secret error message", rec.error)
	end)

	it("never puts a secret into the log", function()
		_G.UnitHealth = function()
			return mock.secret("hp")
		end
		local rec = probe("print('hp', UnitHealth('player')) return 1")
		assert.are.equal("hp <secret>", rec.log[1])
	end)

	it("counts allowed names the client lacks", function()
		local counts = ns.Sandbox.build(_G)
		assert.is_true(counts.allowed > 1000)
		assert.is_true(counts.missing > 0) -- the mock has few functions
	end)
end)
