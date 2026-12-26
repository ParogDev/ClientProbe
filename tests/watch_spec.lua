local mock = require("tests.wow_mock")

local QUEUE = {
	format = 1,
	id = "q-watch",
	probes = { { id = "build", label = "Client build", code = "return GetBuildInfo()" } },
	watch = { spells = { 12042, 10060 } },
}

local world -- what the mocked client answers; each test changes it

-- The client reads the watch makes, as plain functions over `world`.
local function client()
	world = {
		combat = false,
		instance = false,
		units = { party1 = true },
		auraIds = { 11, 12 },
		auraData = function(_, id)
			return { spellId = 21000 + id, expirationTime = 5, duration = 10, sourceUnit = "player" }
		end,
		bySpell = function()
			return nil
		end,
	}
	_G.IsInInstance = function()
		return world.instance, world.instance and "party" or "none"
	end
	_G.InCombatLockdown = function()
		return world.combat
	end
	_G.UnitExists = function(unit)
		return world.units[unit] == true
	end
	_G.UnitCastingInfo = function()
		return nil
	end
	_G.UnitChannelInfo = function()
		return nil
	end
	_G.UnitInParty = function(name)
		return name == "Friend"
	end
	_G.Ambiguate = function(name)
		return (name:gsub("%-.*", ""))
	end
	_G.C_ChatInfo.InChatMessagingLockdown = function()
		return world.instance
	end
	_G.C_Secrets = {
		HasSecretRestrictions = function()
			return world.combat
		end,
		ShouldAurasBeSecret = function()
			return world.combat
		end,
		ShouldSpellAuraBeSecret = function(id)
			return world.combat and id ~= 10060
		end,
		ShouldUnitAuraInstanceBeSecret = function()
			return world.combat
		end,
		ShouldUnitIdentityBeSecret = function()
			return false
		end,
		ShouldUnitSpellCastingBeSecret = function()
			return world.combat
		end,
		ShouldUnitSpellCastBeSecret = function()
			return world.combat
		end,
		GetSpellAuraSecrecy = function(id)
			return id == 10060 and 0 or 2
		end,
		GetSpellCastSecrecy = function()
			return 2
		end,
		GetSpellCooldownSecrecy = function()
			return 1
		end,
	}
	_G.C_UnitAuras = {
		GetUnitAuraInstanceIDs = function()
			return world.auraIds
		end,
		GetAuraDataByAuraInstanceID = function(unit, id)
			return world.auraData(unit, id)
		end,
		GetUnitAuraBySpellID = function(unit, id)
			return world.bySpell(unit, id)
		end,
		IsAuraFilteredOutByInstanceID = function()
			return true
		end,
	}
end

local function boot(queue)
	local ns = mock.load(queue or QUEUE)
	client()
	_G.ClientProbeDB = nil
	mock.fire("ADDON_LOADED", "ClientProbe")
	mock.fire("PLAYER_LOGIN")
	mock.fire("PLAYER_ENTERING_WORLD")
	return ns
end

local function started()
	local ns = boot()
	ns.slash("run")
	return ns, ns.db.runs[1].watch, ns.Watch.frame
end

-- Fails when the record holds a secret token or one of the given strings, as a key or as a value.
local function assertClean(t, forbidden, path)
	path = path or "watch"
	for k, v in pairs(t) do
		for _, x in ipairs({ k, v }) do
			assert.is_false(issecretvalue(x), "a secret value at " .. path)
			if type(x) == "string" then
				for _, word in ipairs(forbidden or {}) do
					assert.is_nil(x:find(word, 1, true), word .. " stored at " .. path)
				end
			end
		end
		if type(v) == "table" then
			assertClean(v, forbidden, path .. "." .. tostring(k))
		end
	end
end

describe("watch request in the queue", function()
	it("is checked, copied and part of what the player approves", function()
		local Q = mock.load().QueueFile
		local q = assert(Q.check(QUEUE))
		assert.are.same({ 12042, 10060 }, q.watch.spells)
		local other = assert(Q.check({ format = 1, id = "q", probes = QUEUE.probes, watch = { spells = { 12042 } } }))
		local none = assert(Q.check({ format = 1, id = "q", probes = QUEUE.probes }))
		assert.is_nil(none.watch)
		assert.are_not.equal(Q.canonical(q), Q.canonical(other))
		assert.are_not.equal(Q.canonical(q), Q.canonical(none))
	end)

	it("refuses a watch that is not a short list of spell ids", function()
		local Q = mock.load().QueueFile
		local function reason(watch)
			return select(2, Q.check({ format = 1, id = "q", probes = {}, watch = watch }))
		end
		assert.are.equal("watch must be a table with spells", reason(true))
		assert.are.equal("watch.spells must be a list of positive whole numbers", reason({ spells = { "x" } }))
		local many = {}
		for i = 1, 41 do
			many[i] = i
		end
		assert.are.equal("watch.spells holds 41 ids; the most is 40", reason({ spells = many }))
	end)

	it("waits for the click even when the queue holds no probe", function()
		local ns = boot({ format = 1, id = "q-only-watch", probes = {}, watch = { spells = { 12042 } } })
		assert.are.equal("awaiting-click", ns.queueState.state)
		assert.is_nil(ns.Watch.active())
		local rows = ns.PanelModel.rows("awaiting-click", ns.queueState.q)
		assert.are.equal("watch", rows[1].id)
		assert.truthy(rows[1].body:find("never stores a name", 1, true))
		assert.truthy(rows[1].body:find("12042", 1, true))
	end)
end)

describe("party-signals watch", function()
	it("starts with the run and records each spell's secrecy level", function()
		local ns, watch = started()
		assert.are.equal("party-signals", watch.name)
		assert.are.equal(watch, ns.Watch.active())
		assert.are.same({ aura = "0", cast = "2", cooldown = "1" }, watch.secrecy[10060])
		assert.are.same({ aura = "2", cast = "2", cooldown = "1" }, watch.secrecy[12042])
	end)

	it("carries its counts over a reload of the same queue", function()
		local ns, watch, frame = started()
		frame._OnUpdate(frame, 2)
		local saved = ns.db
		saved.runs[1].watch.contexts.world.cast = nil -- a table the saved file lost
		ns = mock.load(QUEUE)
		client()
		_G.ClientProbeDB = saved
		mock.fire("ADDON_LOADED", "ClientProbe")
		mock.fire("PLAYER_ENTERING_WORLD")
		local again = ns.db.runs[2].watch
		assert.are.equal("unchanged", ns.db.runs[2].approval)
		assert.is_nil(ns.db.runs[1].watch)
		assert.are.equal(2, again.sessions)
		assert.are.equal(watch.startedAt, again.startedAt)
		ns.Watch.frame._OnUpdate(ns.Watch.frame, 2)
		assert.are.equal(2, again.contexts.world.n.samples)
		assert.are.equal(2, again.samples)
		assert.are.same({}, again.contexts.world.cast)
	end)

	it("keeps the error texts and an earlier stop when it carries over", function()
		local ns, watch, frame = started()
		_G.C_UnitAuras.GetUnitAuraInstanceIDs = function()
			error("auras cannot be accessed", 0)
		end
		frame._OnUpdate(frame, 2)
		watch.error = "sample: it stopped"
		local saved = ns.db
		ns = mock.load(QUEUE)
		client()
		_G.ClientProbeDB = saved
		mock.fire("ADDON_LOADED", "ClientProbe")
		mock.fire("PLAYER_ENTERING_WORLD")
		local again = ns.db.runs[2].watch
		assert.are.equal("auras cannot be accessed", again.errors.GetUnitAuraInstanceIDs)
		assert.are.equal("sample: it stopped", again.priorError)
		assert.is_nil(again.error)
		assert.are.equal(again, ns.Watch.active())
	end)

	it("takes no pass while solo and none on the combat event itself", function()
		local _, watch, frame = started()
		world.units = {}
		frame._OnUpdate(frame, 2)
		assert.are.equal(0, watch.samples)
		assert.is_nil(next(watch.contexts))
		world.units = { party1 = true }
		assert.is_nil(frame._events.PLAYER_REGEN_DISABLED)
		frame._OnUpdate(frame, 2)
		assert.are.equal(1, watch.contexts.world.n.samples)
	end)

	it("is switched off by Clear results, since its record is gone", function()
		local ns = started()
		assert.is_true(mock.frames_until_idle()) -- Clear results refuses while the probes still run
		ns.slash("clear")
		assert.is_nil(ns.Watch.active())
		assert.are.equal(0, #ns.db.runs)
	end)

	it("says a restart is needed when the file is not loaded", function()
		local ns = boot()
		ns.Watch = nil
		ns.slash("run")
		assert.truthy(ns.db.runs[1].watch.error:find("Restart the game client", 1, true))
		assert.are.same({ ns.db.runs[1].watch.error }, ns.db.runs[1].problems)
	end)

	it("counts readable buffs out of combat and secret ones in a dungeon fight, by place", function()
		local _, watch, frame = started()
		frame._OnUpdate(frame, 2)
		local town = watch.contexts.world
		assert.are.equal(1, town.n.samples)
		assert.are.equal(1, town.n["auraIds.table"])
		assert.are.equal(2, town.n["auraData.spellId.number"])
		assert.are.equal(1, town.auraData[21011])
		assert.are.equal(2, town.n["bySpell.nil"])
		assert.are.equal(1, town.n["spell.12042.auraSecret.false"])

		world.combat, world.instance = true, true
		world.auraData = function(_, id)
			return { spellId = mock.secret("spell" .. id), expirationTime = mock.secret("t"), duration = 10 }
		end
		world.bySpell = function(_, id)
			return id == 10060 and { expirationTime = 99 } or nil
		end
		frame._OnUpdate(frame, 2)
		local fight = watch.contexts["party+combat"]
		assert.are.equal(1, fight.n.samples)
		assert.are.equal(2, fight.n["auraData.spellId.secret"])
		assert.are.equal(2, fight.n["auraData.expirationTime.secret"])
		assert.are.equal(2, fight.n["auraData.sourceUnit.nil"])
		assert.is_nil(next(fight.auraData))
		assert.are.equal(1, fight.n["bySpell.10060.table"])
		assert.are.equal(1, fight.n["bySpell.expirationTime.number"])
		assert.are.equal(1, fight.n["spell.12042.auraSecret.true"])
		assert.are.equal(1, fight.n["spell.10060.auraSecret.false"])
		assert.are.equal(1, fight.n["chatLockdown.true"])
		assert.are.equal(2, watch.samples)
		assertClean(watch)
	end)

	it("handles a buff list that is secret or cannot be counted", function()
		local _, watch, frame = started()
		world.auraIds = mock.secret("ids")
		frame._OnUpdate(frame, 2)
		assert.are.equal(1, watch.contexts.world.n["auraIds.secret"])
		world.auraIds = { mock.secret("id"), 12 }
		frame._OnUpdate(frame, 2)
		local n = watch.contexts.world.n
		assert.are.equal(1, n["auraIds.table"])
		assert.are.equal(1, n["auraIds.count.number"])
		assert.are.equal(1, n["auraIds.item.secret"])
		assert.are.equal(1, n["auraIds.item.number"])
		assert.are.equal(1, n["auraData.table"])
		assertClean(watch)
	end)

	it("counts cast events by whether the spell id arrived readable", function()
		local _, watch, frame = started()
		frame._OnEvent(frame, "UNIT_SPELLCAST_SUCCEEDED", "party1", "Cast-3-0-0-0-12042", 12042)
		frame._OnEvent(frame, "UNIT_SPELLCAST_SUCCEEDED", "party1", "Cast-3-0-0-0-133", 133)
		world.combat = true
		frame._OnEvent(frame, "UNIT_SPELLCAST_SUCCEEDED", mock.secret("unit"), mock.secret("guid"), mock.secret("id"))
		local town, fight = watch.contexts.world, watch.contexts["world+combat"]
		assert.are.equal(2, town.n["ev.SUCCEEDED.spellID.number"])
		assert.are.equal(1, town.n["ev.SUCCEEDED.watched"])
		assert.are.same({ [12042] = 1, [133] = 1 }, town.cast)
		assert.are.equal(1, fight.n["ev.SUCCEEDED.spellID.secret"])
		assert.are.equal(1, fight.n["ev.SUCCEEDED.unit.secret"])
		assert.is_nil(next(fight.cast))
		assertClean(watch, { "Cast-3" })
	end)

	it("counts added buffs from UNIT_AURA", function()
		local _, watch, frame = started()
		frame._OnEvent(frame, "UNIT_AURA", "party1", {
			isFullUpdate = false,
			addedAuras = { { spellId = 12042 }, { spellId = mock.secret("id") } },
		})
		local n = watch.contexts.world.n
		assert.are.equal(1, n["ev.AURA.added.spellId.number"])
		assert.are.equal(1, n["ev.AURA.added.spellId.secret"])
		assert.are.equal(1, n["ev.AURA.removed.nil"])
		assert.are.same({ [12042] = 1 }, watch.contexts.world.auraEvent)
	end)

	it("counts chat by kind and stores neither the text nor the sender", function()
		local _, watch, frame = started()
		-- guid is the twelfth value of a chat event.
		local guid = "Player-1-0A"
		frame._OnEvent(frame, "CHAT_MSG_WHISPER", "pi me now", "Friend-Realm", 3, 4, 5, 6, 7, 8, 9, 10, 11, guid)
		world.instance = true
		frame._OnEvent(frame, "CHAT_MSG_PARTY", mock.secret("text"), mock.secret("sender"))
		local town, dungeon = watch.contexts.world.n, watch.contexts.party.n
		assert.are.equal(1, town["chat.WHISPER.text.string"])
		assert.are.equal(1, town["chat.WHISPER.sender.string"])
		assert.are.equal(1, town["chat.WHISPER.guid.string"])
		assert.are.equal(1, town["chat.WHISPER.senderInParty.true"])
		assert.are.equal(1, dungeon["chat.PARTY.text.secret"])
		assert.are.equal(1, dungeon["chat.PARTY.sender.secret"])
		assert.are.equal(1, dungeon["chat.PARTY.lockdown.true"])
		assertClean(watch, { "pi me", "Friend", "Realm", "Player-1" })
	end)

	it("names a read that raises once and keeps counting", function()
		local _, watch, frame = started()
		_G.C_UnitAuras.GetUnitAuraInstanceIDs = function()
			error("unit aura access is restricted", 0)
		end
		_G.C_UnitAuras.IsAuraFilteredOutByInstanceID = nil
		frame._OnUpdate(frame, 2)
		frame._OnUpdate(frame, 2)
		assert.are.equal(2, watch.contexts.world.n["auraIds.error"])
		assert.are.equal("unit aura access is restricted", watch.errors.GetUnitAuraInstanceIDs)
		assert.is_nil(watch.error)
		assert.are.equal(2, watch.samples)
	end)

	it("keeps at most MAX_IDS spell ids per source", function()
		local ns, watch, frame = started()
		for id = 1, ns.Watch.MAX_IDS + 5 do
			frame._OnEvent(frame, "UNIT_SPELLCAST_START", "party2", "g", id)
		end
		local count = 0
		for _ in pairs(watch.contexts.world.cast) do
			count = count + 1
		end
		assert.are.equal(ns.Watch.MAX_IDS, count)
		assert.are.equal(5, watch.contexts.world.n["cast.idsDropped"])
	end)

	it("stops and says where when its own code fails", function()
		local ns, watch, frame = started()
		_G.C_Secrets = nil
		frame._OnUpdate(frame, 2)
		assert.truthy(watch.error:find("^sample: "))
		assert.is_nil(ns.Watch.active())
		assert.is_nil(frame._OnUpdate)
		assert.truthy(ns.Watch.summary(watch):find("stopped on an error", 1, true))
	end)

	it("sums up the samples by place", function()
		local ns, watch, frame = started()
		assert.are.equal("The party-signals watch is on. It has taken no sample yet.", ns.Watch.summary(watch))
		frame._OnUpdate(frame, 2)
		assert.are.equal("Party-signals watch, samples by place: world 1.", ns.Watch.summary(watch))
	end)
end)
