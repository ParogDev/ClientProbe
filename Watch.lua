-- The party-signals watch: a fixed recorder that counts which reads about party members come back readable
-- and which come back secret, while you play. A queue asks for it with `watch = { spells = { ... } }` and it
-- starts with the run, so it is approved by the same click.
--
-- What it stores is counts, booleans and spell ids. It never stores a name, a GUID or a word of chat: chat
-- events are looked at only to count whether their text and sender arrived secret. A secret value is never
-- compared, measured or used as a key; kind() asks issecretvalue first and everything else works on its answer.
local _, ns = ...

local Watch = {}
ns.Watch = Watch

Watch.NAME = "party-signals"
Watch.INTERVAL = 2 -- seconds between samples while a party member exists
Watch.MAX_IDS = 60 -- distinct readable spell ids kept per source and context
Watch.MAX_AURAS = 12 -- auras looked at per unit and sample
Watch.MAX_ERROR = 160

local UNITS = { "party1", "party2", "party3", "party4" }
local AURA_FIELDS = { "spellId", "expirationTime", "duration", "sourceUnit" }
local UNIT_EVENTS = {
	"UNIT_SPELLCAST_SUCCEEDED",
	"UNIT_SPELLCAST_START",
	"UNIT_SPELLCAST_CHANNEL_START",
	"UNIT_AURA",
}
local EVENTS = {
	"CHAT_MSG_WHISPER",
	"CHAT_MSG_PARTY",
	"CHAT_MSG_PARTY_LEADER",
}
-- No pass is taken on PLAYER_REGEN_DISABLED: InCombatLockdown() is still false inside that event, so the pass
-- would be filed as out of combat. The next timed pass, at most INTERVAL later, is filed correctly.

local frame = CreateFrame("Frame")
Watch.frame = frame
local active -- the record being filled; it lives in the run, so the client saves it at the next reload
local watched = {} -- spell id -> true for the active record's spells

local function kind(v)
	if issecretvalue and issecretvalue(v) then
		return "secret"
	end
	return type(v)
end
Watch.kind = kind

local function bump(t, key)
	t[key] = (t[key] or 0) + 1
end

-- The word a tally key ends with: true and false for booleans, the number itself for a secrecy level.
local function word(v)
	local k = kind(v)
	if k == "boolean" then
		return v and "true" or "false"
	elseif k == "number" then
		return tostring(v)
	end
	return k
end

local function failed(rec, label, err)
	if rec.errors[label] == nil then
		local text = kind(err) == "string" and err or ("an error of kind " .. kind(err))
		rec.errors[label] = ns.Serialize.cut(text, Watch.MAX_ERROR)
	end
end

local function checked(rec, label, ok, ...)
	if not ok then
		failed(rec, label, (...))
		return false
	end
	return true, ...
end

-- pcall around one client read. A missing function and a raised error both land in rec.errors under the
-- function's name, once, so the result says which read broke.
local function try(rec, label, fn, ...)
	if type(fn) ~= "function" then
		rec.errors[label] = "the client has no such function"
		return false
	end
	return checked(rec, label, pcall(fn, ...))
end

local function flag(rec, c, key, label, fn, ...)
	local ok, v = try(rec, label, fn, ...)
	bump(c.n, key .. "." .. (ok and word(v) or "error"))
end

local function length(t)
	return #t
end

local function index(t, k)
	return t[k]
end

-- Reads t[k] where t may be a table the client forbids reading. Returns the kind and, when readable, the value.
local function peek(t, k)
	local ok, v = pcall(index, t, k)
	if not ok then
		return "error"
	end
	return kind(v), v
end

local function seen(c, source, id)
	local map = c[source]
	if map[id] == nil then
		local count = 0
		for _ in pairs(map) do
			count = count + 1
		end
		if count >= Watch.MAX_IDS then
			bump(c.n, source .. ".idsDropped")
			return
		end
	end
	bump(map, id)
end

-- "world", "party", "raid", "pvp", "arena" or "scenario", with "+combat" while the player is in combat.
function Watch.contextKey()
	local where = "world"
	local ok, inInstance, instanceType = pcall(IsInInstance)
	if ok and kind(inInstance) == "boolean" and inInstance and kind(instanceType) == "string" then
		where = instanceType
	end
	local okC, combat = pcall(InCombatLockdown)
	if okC and kind(combat) == "boolean" and combat then
		where = where .. "+combat"
	end
	return where
end

local function context(rec)
	local key = Watch.contextKey()
	local c = rec.contexts[key]
	if type(c) ~= "table" then
		c = {}
		rec.contexts[key] = c
	end
	-- A record carried over from the saved file is filled in, in case it lost a table on the way.
	for _, k in ipairs({ "n", "cast", "auraData", "auraEvent" }) do
		if type(c[k]) ~= "table" then
			c[k] = {}
		end
	end
	return c
end

local function sampleAura(rec, c, unit, id)
	flag(
		rec,
		c,
		"aura.instanceSecret",
		"ShouldUnitAuraInstanceBeSecret",
		C_Secrets.ShouldUnitAuraInstanceBeSecret,
		unit,
		id
	)
	flag(
		rec,
		c,
		"aura.filteredOutOfImportant",
		"IsAuraFilteredOutByInstanceID",
		C_UnitAuras.IsAuraFilteredOutByInstanceID,
		unit,
		id,
		"HELPFUL|IMPORTANT"
	)
	local ok, data = try(rec, "GetAuraDataByAuraInstanceID", C_UnitAuras.GetAuraDataByAuraInstanceID, unit, id)
	local k = ok and kind(data) or "error"
	bump(c.n, "auraData." .. k)
	if k ~= "table" then
		return
	end
	for _, f in ipairs(AURA_FIELDS) do
		local fk, v = peek(data, f)
		bump(c.n, "auraData." .. f .. "." .. fk)
		if f == "spellId" and fk == "number" then
			seen(c, "auraData", v)
		end
	end
end

local function sampleUnit(rec, c, unit)
	bump(c.n, "units")
	flag(rec, c, "unit.identitySecret", "ShouldUnitIdentityBeSecret", C_Secrets.ShouldUnitIdentityBeSecret, unit)
	flag(rec, c, "unit.castingSecret", "ShouldUnitSpellCastingBeSecret", C_Secrets.ShouldUnitSpellCastingBeSecret, unit)

	-- The list of buffs: is it readable, can it be counted, are its ids readable.
	local ok, ids = try(rec, "GetUnitAuraInstanceIDs", C_UnitAuras.GetUnitAuraInstanceIDs, unit, "HELPFUL")
	local k = ok and kind(ids) or "error"
	bump(c.n, "auraIds." .. k)
	if k == "table" then
		local okN, n = pcall(length, ids)
		local nk = okN and kind(n) or "error"
		bump(c.n, "auraIds.count." .. nk)
		if nk == "number" then
			for i = 1, math.min(n, Watch.MAX_AURAS) do
				local ik, id = peek(ids, i)
				bump(c.n, "auraIds.item." .. ik)
				if ik == "number" then
					sampleAura(rec, c, unit, id)
				end
			end
		end
	end

	-- One buff asked for by spell id. nil means "not on the unit" or "the client will not say": the
	-- spell.<id>.auraSecret tally of the same context tells the two apart.
	for _, id in ipairs(rec.spells) do
		local okA, data = try(rec, "GetUnitAuraBySpellID", C_UnitAuras.GetUnitAuraBySpellID, unit, id)
		local ak = okA and kind(data) or "error"
		bump(c.n, "bySpell." .. ak)
		if ak == "table" then
			bump(c.n, "bySpell." .. id .. ".table")
			bump(c.n, "bySpell.expirationTime." .. (peek(data, "expirationTime")))
		elseif ak == "secret" then
			bump(c.n, "bySpell." .. id .. ".secret")
		end
		flag(
			rec,
			c,
			"spell." .. id .. ".castSecret",
			"ShouldUnitSpellCastBeSecret",
			C_Secrets.ShouldUnitSpellCastBeSecret,
			unit,
			id
		)
	end

	-- The cast bar: spell id is the ninth value of UnitCastingInfo and the eighth of UnitChannelInfo.
	local okC, name, _, _, _, _, _, _, _, castID = try(rec, "UnitCastingInfo", UnitCastingInfo, unit)
	if okC and kind(name) ~= "nil" then
		local ck = kind(castID)
		bump(c.n, "casting.spellID." .. ck)
		if ck == "number" then
			seen(c, "cast", castID)
		end
	end
	local okH, channel, _, _, _, _, _, _, channelID = try(rec, "UnitChannelInfo", UnitChannelInfo, unit)
	if okH and kind(channel) ~= "nil" then
		local ck = kind(channelID)
		bump(c.n, "channel.spellID." .. ck)
		if ck == "number" then
			seen(c, "cast", channelID)
		end
	end
end

-- One pass over the party, every INTERVAL seconds. It counts only while a party member exists.
function Watch.sample(rec)
	local present = {}
	for _, unit in ipairs(UNITS) do
		local ok, exists = pcall(UnitExists, unit)
		if ok and kind(exists) == "boolean" and exists then
			present[#present + 1] = unit
		end
	end
	if #present == 0 then
		return -- solo: nothing to read, and the time is not counted
	end
	local c = context(rec)
	bump(c.n, "samples")
	rec.samples = rec.samples + 1
	rec.lastSampleAt = date("%Y-%m-%d %H:%M:%S")
	flag(rec, c, "chatLockdown", "InChatMessagingLockdown", C_ChatInfo.InChatMessagingLockdown)
	flag(rec, c, "restrictions", "HasSecretRestrictions", C_Secrets.HasSecretRestrictions)
	flag(rec, c, "aurasSecret", "ShouldAurasBeSecret", C_Secrets.ShouldAurasBeSecret)
	for _, id in ipairs(rec.spells) do
		flag(rec, c, "spell." .. id .. ".auraSecret", "ShouldSpellAuraBeSecret", C_Secrets.ShouldSpellAuraBeSecret, id)
	end
	for _, unit in ipairs(present) do
		sampleUnit(rec, c, unit)
	end
end

local function onCast(c, short, unit, _, spellID)
	local key = "ev." .. short
	bump(c.n, key)
	bump(c.n, key .. ".unit." .. kind(unit))
	local sk = kind(spellID)
	bump(c.n, key .. ".spellID." .. sk)
	if sk == "number" then
		seen(c, "cast", spellID)
		if watched[spellID] then
			bump(c.n, key .. ".watched")
		end
	end
end

local function onAura(c, unit, info)
	bump(c.n, "ev.AURA")
	bump(c.n, "ev.AURA.unit." .. kind(unit))
	local ik = kind(info)
	bump(c.n, "ev.AURA.info." .. ik)
	if ik ~= "table" then
		return
	end
	bump(c.n, "ev.AURA.removed." .. (peek(info, "removedAuraInstanceIDs")))
	local ak, added = peek(info, "addedAuras")
	bump(c.n, "ev.AURA.added." .. ak)
	if ak ~= "table" then
		return
	end
	local okN, n = pcall(length, added)
	if not okN or kind(n) ~= "number" then
		bump(c.n, "ev.AURA.added.count." .. (okN and kind(n) or "error"))
		return
	end
	for i = 1, math.min(n, Watch.MAX_AURAS) do
		local ek, aura = peek(added, i)
		if ek == "table" then
			local sk, id = peek(aura, "spellId")
			bump(c.n, "ev.AURA.added.spellId." .. sk)
			if sk == "number" then
				seen(c, "auraEvent", id)
			end
		else
			bump(c.n, "ev.AURA.added.item." .. ek)
		end
	end
end

-- text and sender are looked at and dropped: only their kinds are counted. guid is the twelfth value.
local function onChat(rec, c, short, text, sender, _, _, _, _, _, _, _, _, _, guid)
	local key = "chat." .. short
	bump(c.n, key)
	bump(c.n, key .. ".text." .. kind(text))
	local sk = kind(sender)
	bump(c.n, key .. ".sender." .. sk)
	bump(c.n, key .. ".guid." .. kind(guid))
	flag(rec, c, key .. ".lockdown", "InChatMessagingLockdown", C_ChatInfo.InChatMessagingLockdown)
	if sk == "string" then
		local okA, short2 = try(rec, "Ambiguate", Ambiguate, sender, "none")
		if okA and kind(short2) == "string" then
			flag(rec, c, key .. ".senderInParty", "UnitInParty", UnitInParty, short2)
		end
	end
end

function Watch.event(rec, event, ...)
	local c = context(rec)
	if event == "UNIT_AURA" then
		onAura(c, ...)
	elseif event:find("^UNIT_SPELLCAST_") then
		onCast(c, event:sub(16), ...)
	elseif event:find("^CHAT_MSG_") then
		onChat(rec, c, event:sub(10), ...)
	end
end

-- An error inside the watch ends it: a recorder that throws every two seconds would bury the error log.
local function guarded(rec, where, fn, ...)
	local ok, err = pcall(fn, ...)
	if ok then
		return
	end
	local text = kind(err) == "string" and err or ("an error of kind " .. kind(err))
	rec.error = where .. ": " .. ns.Serialize.cut(text, Watch.MAX_ERROR)
	ns.lastError = { where = "watch " .. where, error = rec.error, at = date("%Y-%m-%d %H:%M:%S") }
	Watch.stop()
end

function Watch.stop()
	frame:UnregisterAllEvents()
	frame:SetScript("OnUpdate", nil)
	frame:SetScript("OnEvent", nil)
	if active then
		active.stoppedAt = date("%Y-%m-%d %H:%M:%S")
	end
	active = nil
end

-- Starts the watch for a checked queue's watch table and returns the record to store in the run.
-- prior is the record the same queue filled in an earlier session: its counts are kept and added to, so a
-- reload between the fight and the read does not lose them.
function Watch.start(spec, prior)
	Watch.stop()
	local rec = {
		name = Watch.NAME,
		startedAt = date("%Y-%m-%d %H:%M:%S"),
		sessions = 1,
		spells = {},
		secrecy = {},
		contexts = {},
		errors = {},
		samples = 0,
	}
	if type(prior) == "table" and prior.name == Watch.NAME and type(prior.contexts) == "table" then
		rec.startedAt = type(prior.startedAt) == "string" and prior.startedAt or rec.startedAt
		rec.sessions = (tonumber(prior.sessions) or 1) + 1
		rec.contexts = prior.contexts
		rec.samples = tonumber(prior.samples) or 0
		rec.lastSampleAt = prior.lastSampleAt
		-- The error texts belong to the counts they explain, and an earlier stop is still worth knowing.
		rec.errors = type(prior.errors) == "table" and prior.errors or rec.errors
		rec.priorError = prior.error or prior.priorError
	end
	watched = {}
	for i, id in ipairs(spec.spells or {}) do
		rec.spells[i] = id
		watched[id] = true
		-- 0 never secret, 1 always secret, 2 secret in some contexts (Enum.SecrecyLevel).
		local level = {}
		for field, name in pairs({
			aura = "GetSpellAuraSecrecy",
			cast = "GetSpellCastSecrecy",
			cooldown = "GetSpellCooldownSecrecy",
		}) do
			local ok, v = try(rec, name, C_Secrets[name], id)
			level[field] = ok and word(v) or "error"
		end
		rec.secrecy[id] = level
	end
	active = rec
	for _, e in ipairs(UNIT_EVENTS) do
		frame:RegisterUnitEvent(e, "party1", "party2", "party3", "party4")
	end
	for _, e in ipairs(EVENTS) do
		frame:RegisterEvent(e)
	end
	frame:SetScript("OnEvent", function(_, event, ...)
		guarded(rec, event, Watch.event, rec, event, ...)
	end)
	local waited = Watch.INTERVAL -- the first frame samples at once
	frame:SetScript("OnUpdate", function(_, elapsed)
		waited = waited + elapsed
		if waited < Watch.INTERVAL then
			return
		end
		waited = 0
		guarded(rec, "sample", Watch.sample, rec)
	end)
	return rec
end

function Watch.active()
	return active
end

-- One line for the panel and the chat frame on what the watch has seen so far.
function Watch.summary(rec)
	if type(rec) ~= "table" then
		return nil
	end
	if rec.error then
		return "The party-signals watch stopped on an error: " .. tostring(rec.error)
	end
	local keys = {}
	for key, c in pairs(type(rec.contexts) == "table" and rec.contexts or {}) do
		keys[#keys + 1] = ("%s %d"):format(key, tonumber(type(c.n) == "table" and c.n.samples) or 0)
	end
	table.sort(keys)
	if #keys == 0 then
		return "The party-signals watch is on. It has taken no sample yet."
	end
	return "Party-signals watch, samples by place: " .. table.concat(keys, ", ") .. "."
end
