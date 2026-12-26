-- Checks the queue Queue.lua assigned to ns.queue, and builds its canonical text and fingerprint.
-- A queue that breaks a rule is refused whole: no probe runs, and the reason names the rule.
local _, ns = ...

local Serialize = ns.Serialize

local QueueFile = {}
ns.QueueFile = QueueFile

QueueFile.FORMAT = 1
QueueFile.MAX_PROBES = 50
QueueFile.MAX_ACTIONS = 5
QueueFile.MAX_CODE = 8192
QueueFile.MAX_QUEUE = 131072
QueueFile.MAX_NOTE = 200
QueueFile.MAX_LABEL = 80
QueueFile.MAX_REASON = 120
QueueFile.MAX_ACTION_NAME = 40
QueueFile.MAX_DELAY = 30
QueueFile.MAX_PRELOAD = 200
QueueFile.MAX_WATCH_SPELLS = 40

local KNOWN = {
	queue = {
		format = true,
		id = true,
		note = true,
		ack = true,
		delay = true,
		preload = true,
		probes = true,
		actions = true,
		watch = true,
	},
	probe = { id = true, label = true, code = true },
	action = { action = true, args = true, reason = true },
	preload = { items = true, spells = true },
	watch = { spells = true },
}

local function validId(s)
	return type(s) == "string" and #s >= 1 and #s <= 64 and not s:find("[^A-Za-z0-9_%-]")
end

local function isList(t)
	if type(t) ~= "table" then
		return false
	end
	local n = 0
	for _ in pairs(t) do
		n = n + 1
	end
	return n == #t
end

-- Text shown to the player holds no control bytes (no fake lines, no NUL that cuts the display short).
-- Code may hold tab and newline.
local function hasControl(s, code)
	if code then
		return s:find("[%z\1-\8\11-\31\127]") ~= nil
	end
	return s:find("[%z\1-\31\127]") ~= nil
end

QueueFile.MAX_IGNORED = 50

-- Keeps the list of unknown field names short: it is copied into every run.
local function capFields(list)
	if #list <= QueueFile.MAX_IGNORED then
		return list
	end
	local out = {}
	for i = 1, QueueFile.MAX_IGNORED do
		out[i] = list[i]
	end
	out[#out + 1] = (#list - QueueFile.MAX_IGNORED) .. " more"
	return out
end

local function unknownFields(t, known, prefix, out)
	local names = {}
	for k in pairs(t) do
		if not known[k] then
			local name = type(k) == "string" and k or tostring(k)
			names[#names + 1] = prefix .. (Serialize.cut(name:gsub("[%z\1-\31\127]", "?"), 64))
		end
	end
	table.sort(names)
	for _, n in ipairs(names) do
		out[#out + 1] = n
	end
end

local function formatRefusal(f)
	if type(f) ~= "number" then
		return "Queue.lua has no format field. This ClientProbe understands format " .. QueueFile.FORMAT .. "."
	end
	if f > QueueFile.FORMAT then
		return ("Queue.lua uses format %s. This ClientProbe understands format %d. Update the addon."):format(
			tostring(f),
			QueueFile.FORMAT
		)
	end
	return ("Queue.lua uses format %s. This ClientProbe understands format %d."):format(tostring(f), QueueFile.FORMAT)
end

local function checkIdList(list, what, most)
	if list == nil then
		return nil
	end
	if not isList(list) then
		return what .. " must be a list of ids"
	end
	most = most or QueueFile.MAX_PRELOAD
	if #list > most then
		return ("%s holds %d ids; the most is %d"):format(what, #list, most)
	end
	for _, v in ipairs(list) do
		if type(v) ~= "number" or v < 1 or v % 1 ~= 0 then
			return what .. " must be a list of positive whole numbers"
		end
	end
	return nil
end

local function copyList(list)
	local out = {}
	for i, v in ipairs(list or {}) do
		out[i] = v
	end
	return out
end

local function checkArgs(args, where)
	if args == nil then
		return nil
	end
	if type(args) ~= "table" then
		return where .. ": args must be a table"
	end
	for k, v in pairs(args) do
		local vt = type(v)
		if type(k) ~= "string" or (vt ~= "string" and vt ~= "number" and vt ~= "boolean") then
			return where .. ": args holds only named strings, numbers and booleans"
		end
	end
	return nil
end

-- Returns nil, reason for a refused queue, or a checked copy: { format, id, note, ack, delay, preload,
-- probes, actions, watch, ignoredFields }. watch is nil when the queue asks for none.
function QueueFile.check(q)
	if type(q) ~= "table" then
		return nil, "queue file did not load"
	end
	if q.format ~= QueueFile.FORMAT then
		return nil, formatRefusal(q.format)
	end
	if not validId(q.id) then
		return nil, "id must be 1 to 64 characters from A-Z, a-z, 0-9, _ and -"
	end
	local ignored = {}
	unknownFields(q, KNOWN.queue, "", ignored)
	if q.note ~= nil and (type(q.note) ~= "string" or #q.note > QueueFile.MAX_NOTE or hasControl(q.note)) then
		return nil, "note must be one line of at most " .. QueueFile.MAX_NOTE .. " characters"
	end
	local ack = {}
	if q.ack ~= nil then
		if not isList(q.ack) then
			return nil, "ack must be a list of queue ids"
		end
		for _, a in ipairs(q.ack) do
			if not validId(a) then
				return nil, "ack must be a list of queue ids"
			end
			ack[#ack + 1] = a
		end
	end
	local delay = q.delay or 0
	if type(delay) ~= "number" or delay < 0 or delay > QueueFile.MAX_DELAY then
		return nil, "delay must be a number of seconds from 0 to " .. QueueFile.MAX_DELAY
	end
	local preload = { items = {}, spells = {} }
	if q.preload ~= nil then
		if type(q.preload) ~= "table" then
			return nil, "preload must be a table with items and spells"
		end
		unknownFields(q.preload, KNOWN.preload, "preload.", ignored)
		local err = checkIdList(q.preload.items, "preload.items") or checkIdList(q.preload.spells, "preload.spells")
		if err then
			return nil, err
		end
		preload.items = copyList(q.preload.items)
		preload.spells = copyList(q.preload.spells)
	end
	if not isList(q.probes) then
		return nil, "probes must be a list"
	end
	if #q.probes > QueueFile.MAX_PROBES then
		return nil, ("probes holds %d entries; the most is %d"):format(#q.probes, QueueFile.MAX_PROBES)
	end
	local total, seen, probes = #(q.note or ""), {}, {}
	for i, p in ipairs(q.probes) do
		local where = "probes[" .. i .. "]"
		if type(p) ~= "table" then
			return nil, where .. " must be a table"
		end
		if not validId(p.id) then
			return nil, where .. ".id must be 1 to 64 characters from A-Z, a-z, 0-9, _ and -"
		end
		if seen[p.id] then
			return nil, where .. ".id " .. p.id .. " is used twice"
		end
		seen[p.id] = true
		if type(p.label) ~= "string" or p.label == "" or #p.label > QueueFile.MAX_LABEL or hasControl(p.label) then
			return nil, where .. ".label must be 1 to " .. QueueFile.MAX_LABEL .. " characters on one line"
		end
		if type(p.code) ~= "string" or #p.code > QueueFile.MAX_CODE then
			return nil, where .. ".code must be a string of at most " .. QueueFile.MAX_CODE .. " bytes"
		end
		if hasControl(p.code, true) then
			return nil, where .. ".code holds a control character other than tab and newline"
		end
		unknownFields(p, KNOWN.probe, where .. ".", ignored)
		total = total + #p.code + #p.label
		probes[i] = { id = p.id, label = p.label, code = p.code }
	end
	local actions = {}
	if q.actions ~= nil then
		if not isList(q.actions) or #q.actions > QueueFile.MAX_ACTIONS then
			return nil, "actions must be a list of at most " .. QueueFile.MAX_ACTIONS .. " requests"
		end
		for i, a in ipairs(q.actions) do
			local where = "actions[" .. i .. "]"
			if
				type(a) ~= "table"
				or type(a.action) ~= "string"
				or a.action == ""
				or #a.action > QueueFile.MAX_ACTION_NAME
				or hasControl(a.action)
			then
				return nil,
					where .. ".action must name an action in at most " .. QueueFile.MAX_ACTION_NAME .. " characters"
			end
			if
				a.reason ~= nil
				and (type(a.reason) ~= "string" or #a.reason > QueueFile.MAX_REASON or hasControl(a.reason))
			then
				return nil, where .. ".reason must be at most " .. QueueFile.MAX_REASON .. " characters on one line"
			end
			local err = checkArgs(a.args, where)
			if err then
				return nil, err
			end
			unknownFields(a, KNOWN.action, where .. ".", ignored)
			local args = {}
			for k, v in pairs(a.args or {}) do
				args[k] = v
				total = total + #k + #tostring(v)
			end
			total = total + #a.action + #(a.reason or "")
			actions[i] = { action = a.action, args = args, reason = a.reason }
		end
	end
	local watch
	if q.watch ~= nil then
		if type(q.watch) ~= "table" then
			return nil, "watch must be a table with spells"
		end
		unknownFields(q.watch, KNOWN.watch, "watch.", ignored)
		local err = checkIdList(q.watch.spells, "watch.spells", QueueFile.MAX_WATCH_SPELLS)
		if err then
			return nil, err
		end
		watch = { spells = copyList(q.watch.spells) }
	end
	if total > QueueFile.MAX_QUEUE then
		return nil, "the queue holds more than 128 KiB of text"
	end
	return {
		format = q.format,
		id = q.id,
		note = q.note,
		ack = ack,
		delay = delay,
		preload = preload,
		probes = probes,
		actions = actions,
		watch = watch,
		ignoredFields = capFields(ignored),
	}
end

local function field(s)
	s = tostring(s)
	return #s .. ":" .. s .. "\n"
end

-- The text the player approves: probe ids, labels and code, then the action requests, in order, then the
-- watch request with its spell ids.
-- id, note and ack are left out, so asking the same questions again needs no click. Length prefixes keep two
-- different queues from joining into the same text.
function QueueFile.canonical(q)
	local out = {}
	for _, p in ipairs(q.probes) do
		out[#out + 1] = "probe\n" .. field(p.id) .. field(p.label) .. field(p.code)
	end
	for _, a in ipairs(q.actions or {}) do
		local keys = {}
		for k in pairs(a.args or {}) do
			keys[#keys + 1] = k
		end
		table.sort(keys)
		local args = {}
		for _, k in ipairs(keys) do
			args[#args + 1] = field(k) .. field(type(a.args[k]) .. ":" .. tostring(a.args[k]))
		end
		out[#out + 1] = "action\n" .. field(a.action) .. field(#keys) .. table.concat(args) .. field(a.reason or "")
	end
	if q.watch then
		local ids = {}
		for i, id in ipairs(q.watch.spells) do
			ids[i] = field(id)
		end
		out[#out + 1] = "watch\n" .. field(#ids) .. table.concat(ids)
	end
	return table.concat(out)
end

local function xor8(a, b)
	local r, bitValue = 0, 1
	for _ = 1, 8 do
		local x, y = a % 2, b % 2
		if x ~= y then
			r = r + bitValue
		end
		a, b, bitValue = (a - x) / 2, (b - y) / 2, bitValue * 2
	end
	return r
end

-- 32-bit FNV-1a as 8 hex digits, in plain arithmetic (no bit library, exact in doubles):
-- h * 16777619 = h * 403 + h * 2^24, and h * 2^24 mod 2^32 = (h mod 256) * 2^24.
function QueueFile.fingerprint(s)
	local h = 2166136261
	for i = 1, #s do
		local low = h % 256
		h = h - low + xor8(low, s:byte(i))
		h = (h * 403 + (h % 256) * 16777216) % 4294967296
	end
	return ("%08x"):format(h)
end
