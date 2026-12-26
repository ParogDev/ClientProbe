-- What the panel says, without the widgets: the status line, the problem lines, the row texts and the
-- diagnostics block. Pure functions over the queue state and ClientProbeDB, so busted can check every sentence.
-- Everything that came from the queue or a probe result goes through text() or code() before it is shown.
local _, ns = ...

local Model = {}
ns.PanelModel = Model

Model.MAX_ROW_TEXT = 6000
Model.STATUSES = { "ok", "error", "secret", "blocked", "skipped" }

local function plural(n, one, many)
	return n == 1 and one or many
end

-- One line of text from the queue or a result: | doubled (no links, textures or colours) and control bytes
-- written as \<number>, so a string cannot fake a new line on the panel.
function Model.text(s)
	s = tostring(s):gsub("[%z\1-\31\127]", function(c)
		return "\\" .. c:byte()
	end)
	return (s:gsub("|", "||"))
end

-- Probe code as shown in review: lines kept, tabs as four spaces, every other control byte written out.
function Model.code(s)
	s = tostring(s):gsub("\t", "    "):gsub("[%z\1-\9\11-\31\127]", function(c)
		return "\\" .. c:byte()
	end)
	return (s:gsub("|", "||"))
end

-- ---------------------------------------------------------------------------------------------------------
-- Status line
-- ---------------------------------------------------------------------------------------------------------

-- info: { state, probes (queue probe count), index, total (while running), savedRuns (runs loaded from disk),
-- ranHere (a run started this session) }
function Model.statusLine(info)
	local s = info.state
	if s == "awaiting-click" then
		local n = info.probes or 0
		return ("%d new %s waiting for you to review."):format(n, plural(n, "probe is", "probes are"))
	elseif s == "running" then
		return ("Running probe %d of %d."):format(math.min(info.index or 1, info.total or 0), info.total or 0)
	elseif s == "approved" then
		return "The approved queue starts in a moment."
	elseif s == "done" then
		return "Results are in memory. They reach disk at the next reload or logout."
	elseif s == "discarded" then
		return "Queue discarded. Nothing ran. New questions arrive at the next reload."
	elseif s == "refused" then
		return "The queue was refused. Nothing ran. New questions arrive at the next reload."
	end
	if (info.savedRuns or 0) > 0 and not info.ranHere then
		return "Last results are saved. New questions arrive at the next reload."
	end
	return "No questions queued. New questions arrive at the next reload."
end

-- ---------------------------------------------------------------------------------------------------------
-- Problems: red lines, each naming the link that broke
-- ---------------------------------------------------------------------------------------------------------

function Model.refusalLine(reason)
	reason = tostring(reason or "unknown reason")
	if reason == "queue file did not load" then
		return "Queue.lua did not load. Look for a syntax error in BugSack."
	end
	if reason:sub(1, 9) == "Queue.lua" then
		return Model.text(reason)
	end
	return "Queue.lua was refused: " .. Model.text(reason) .. "."
end

-- ctx: { state, reason, bugGrabber (boolean), run (the run shown), lastError ({ where, error }) }
function Model.problems(ctx)
	local out = {}
	if ctx.bugGrabber == false then
		out[#out + 1] = "BugGrabber is not installed. Lua errors from this addon will not be recorded."
	end
	if ctx.state == "refused" then
		out[#out + 1] = Model.refusalLine(ctx.reason)
	end
	local run = ctx.run
	if type(run) == "table" then
		local secret = type(run.counts) == "table" and tonumber(run.counts.secret) or 0
		if secret > 0 then
			out[#out + 1] = ("%d %s secret values. You are in an instance or encounter, or test mode is on."):format(
				secret,
				plural(secret, "probe returned", "probes returned")
			)
		end
		for _, p in ipairs(type(run.problems) == "table" and run.problems or {}) do
			out[#out + 1] = Model.text(p)
		end
	end
	if type(ctx.lastError) == "table" then
		out[#out + 1] = ("Internal error in %s: %s"):format(
			Model.text(ctx.lastError.where or "?"),
			Model.text(ns.Serialize.cut(tostring(ctx.lastError.error or "?"), 300))
		)
	end
	return out
end

-- ---------------------------------------------------------------------------------------------------------
-- Header, last run, rows
-- ---------------------------------------------------------------------------------------------------------

function Model.header(version, queueId, fingerprint)
	return ("ClientProbe %s   queue %s   fingerprint %s"):format(
		Model.text(version or "?"),
		queueId and Model.text(queueId) or "-",
		fingerprint and Model.text(fingerprint) or "-"
	)
end

function Model.lastRunLine(run)
	if type(run) ~= "table" then
		return "Last run: none yet."
	end
	local c = type(run.counts) == "table" and run.counts or {}
	local parts = {}
	for _, s in ipairs(Model.STATUSES) do
		parts[#parts + 1] = (tonumber(c[s]) or 0) .. " " .. s
	end
	local slow = type(run.slowest) == "table" and run.slowest or {}
	local line = ("Last run %s at %s: %s."):format(
		Model.text(run.queueId or "?"),
		Model.text(run.finishedAt or "(not finished)"),
		table.concat(parts, ", ")
	)
	if slow.id then
		line = line .. (" Slowest: %s, %s ms."):format(Model.text(slow.id), Model.text(slow.ms or "?"))
	end
	return line
end

local STATUS_COLOR = {
	ok = "ff33dd55",
	error = "ffff4040",
	secret = "ffcc88ff",
	blocked = "ffff9933",
	skipped = "ff999999",
	waiting = "ff999999",
}

-- The coloured status word of a row. Only the addon's own words get colour codes.
function Model.statusTag(status, ms)
	local tag = STATUS_COLOR[status] and status or "waiting"
	local out = "|c" .. STATUS_COLOR[tag] .. tag .. "|r"
	if tonumber(ms) and ms > ns.SLOW_MS then
		out = out .. " |cffffcc00slow " .. ms .. " ms|r"
	end
	return out
end

-- An encoded result value (see Serialize) as one readable line of text, cut at max bytes.
local function encoded(v, depth, out, budget)
	if budget.left <= 0 then
		return
	end
	local function put(s)
		out[#out + 1] = s
		budget.left = budget.left - #s
	end
	local t = type(v)
	if t == "string" then
		put('"' .. Model.text(v) .. '"')
	elseif t ~= "table" then
		put(Model.text(v))
	elseif type(v.__t) == "string" then
		put(
			"<"
				.. Model.text(v.__t)
				.. (v.why and (": " .. Model.text(v.why)) or "")
				.. (v.v and (" " .. Model.text(v.v)) or "")
				.. ">"
		)
	elseif depth > 6 then
		put("{...}")
	else
		local keys = {}
		for k in pairs(v) do
			keys[#keys + 1] = k
		end
		table.sort(keys, function(a, b)
			local ta, tb = type(a), type(b)
			if ta ~= tb then
				return ta == "number"
			end
			return a < b
		end)
		put("{ ")
		for i, k in ipairs(keys) do
			if budget.left <= 0 then
				break
			end
			if i > 1 then
				put(", ")
			end
			put((type(k) == "number" and ("[" .. k .. "]") or Model.text(k)) .. " = ")
			encoded(v[k], depth + 1, out, budget)
		end
		put(" }")
	end
end

function Model.valueText(v, max)
	local out, budget = {}, { left = max or Model.MAX_ROW_TEXT }
	encoded(v, 1, out, budget)
	local s = table.concat(out)
	if budget.left <= 0 then
		s = ns.Serialize.cut(s, max or Model.MAX_ROW_TEXT) .. " ..."
	end
	return s
end

-- The expanded part of a result row: values, error, log, problems. One string with newlines.
function Model.detail(res)
	local lines = {}
	if type(res) ~= "table" then
		return "Not run yet."
	end
	if res.status == "skipped" then
		lines[#lines + 1] = "Skipped: the run stopped before this probe."
	end
	if res.error then
		lines[#lines + 1] = "Error: " .. Model.text(res.error)
	end
	local values = type(res.values) == "table" and res.values or {}
	for i = 1, tonumber(res.n) or #values do
		lines[#lines + 1] = ("Value %d: %s"):format(i, Model.valueText(values[i], 2000))
	end
	if res.n == 0 and not res.error and res.status ~= "skipped" then
		lines[#lines + 1] = "Returned nothing."
	end
	if res.truncated then
		lines[#lines + 1] = "A size, depth or key cap cut this result."
	end
	for _, l in ipairs(type(res.log) == "table" and res.log or {}) do
		lines[#lines + 1] = "print: " .. Model.text(l)
	end
	for _, p in ipairs(type(res.problems) == "table" and res.problems or {}) do
		lines[#lines + 1] = "Problem: " .. Model.text(p)
	end
	if res.ms then
		lines[#lines + 1] = ("Ran in %s ms."):format(Model.text(res.ms))
	end
	local s = table.concat(lines, "\n")
	return (ns.Serialize.cut(s, Model.MAX_ROW_TEXT))
end

-- What the watch does, in the words the player approves. The watch is addon code, so there is no code to show:
-- the text says what it counts and what it never stores.
function Model.watchText(watch)
	local ids = {}
	for i, id in ipairs(watch.spells or {}) do
		ids[i] = tostring(id)
	end
	return table.concat({
		"The queue asks for the party-signals watch. It is part of the addon, not code from the queue.",
		"Until the next reload it counts, for party1 to party4, whether their buffs, casts and cast events",
		"can be read or arrive secret, in and out of combat, and whether party chat and whispers arrive",
		"with secret text and sender.",
		"It stores counts and spell ids. It never stores a name, a GUID or chat text, and it sends nothing.",
		"Spell ids asked about: " .. (#ids > 0 and table.concat(ids, ", ") or "none") .. ".",
	}, "\n")
end

-- Rows for the probe list. Review mode lists the queue with full code; otherwise the run in memory (with the
-- probes it has not reached as waiting), else the last run from disk.
-- Returns list of { id, title, status, ms, body, review }.
function Model.rows(state, q, run)
	local rows = {}
	if state == "awaiting-click" and q then
		for i, p in ipairs(q.probes) do
			rows[i] = {
				id = p.id,
				title = ("%d. %s  |cff888888[%s]|r"):format(i, Model.text(p.label), Model.text(p.id)),
				body = Model.code(p.code),
				review = true,
			}
		end
		if q.watch then
			rows[#rows + 1] = {
				id = "watch",
				title = ("%d. Watch: party signals"):format(#rows + 1),
				body = Model.code(Model.watchText(q.watch)),
				review = true,
			}
		end
		return rows
	end
	if type(run) ~= "table" then
		return rows
	end
	local probes = type(run.probes) == "table" and run.probes or {}
	for i, res in ipairs(probes) do
		rows[i] = {
			id = res.id,
			title = ("%d. %s"):format(i, Model.text(res.label or res.id or "?")),
			status = res.status,
			ms = res.ms,
			res = res,
		}
	end
	if q and q.id == run.queueId and (state == "running" or state == "approved") then
		for i = #probes + 1, #q.probes do
			rows[i] = { id = q.probes[i].id, title = ("%d. %s"):format(i, Model.text(q.probes[i].label)) }
		end
	end
	return rows
end

-- ---------------------------------------------------------------------------------------------------------
-- Diagnostics: the selftest, the settings and the last run's counts and problems. No code, no values.
-- ---------------------------------------------------------------------------------------------------------

local function flatten(t, prefix, out, depth)
	local keys = {}
	for k in pairs(t) do
		keys[#keys + 1] = tostring(k)
	end
	table.sort(keys)
	for _, k in ipairs(keys) do
		local v = t[k]
		if v == nil then
			v = t[tonumber(k)]
		end
		if type(v) == "table" and depth < 4 then
			flatten(v, prefix .. k .. ".", out, depth + 1)
		elseif type(v) ~= "table" then
			out[#out + 1] = prefix .. k .. " = " .. tostring(v)
		end
	end
end

-- redact: function(s) -> s, or nil when redaction is off.
function Model.diagnostics(db, run, redact)
	local out = { "ClientProbe diagnostics" }
	flatten(type(db.selftest) == "table" and db.selftest or {}, "selftest.", out, 1)
	flatten(type(db.settings) == "table" and db.settings or {}, "settings.", out, 1)
	if type(db.refused) == "table" then
		flatten(db.refused, "refused.", out, 1)
	end
	if type(run) == "table" then
		local summary = {
			queueId = run.queueId,
			fingerprint = run.fingerprint,
			startedAt = run.startedAt,
			finishedAt = run.finishedAt,
			approval = run.approval,
			redacted = run.redacted,
			restrictions = run.restrictions,
			counts = run.counts,
			slowest = run.slowest,
			problems = run.problems,
			ignoredFields = run.ignoredFields,
		}
		flatten(summary, "lastRun.", out, 1)
	else
		out[#out + 1] = "lastRun = none"
	end
	local s = table.concat(out, "\n")
	if redact then
		s = redact(s)
	end
	return s
end
