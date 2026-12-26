-- Addon entry: SavedVariables, the queue's life (check, ack, approval, run), the runner that takes one probe
-- per frame, the slash commands that stand in for the panel until it exists, and the selftest contract.
local ADDON, ns = ...

-- No ClientProbe global: nothing outside this file list should reach the namespace or the approval record.

local QueueFile, Sandbox, Redact = ns.QueueFile, ns.Sandbox, ns.Redact

ns.VERSION = "0.4.0"
ns.FORMAT = 1
ns.MAX_RUNS = 5
ns.MAX_RUNS_BYTES = 1048576
ns.MAX_RUN_BYTES = 262144
ns.START_DELAY = 1
ns.PRELOAD_WAIT = 5
ns.SLOW_MS = 50

local DEFAULTS = { redact = true, alwaysAsk = false, openAtLogin = true }
local STATUSES = { "ok", "error", "secret", "blocked", "skipped" }
local RESTRICTION_CVAR = "addonChatRestrictionsForced"

local function now()
	return date("%Y-%m-%d %H:%M:%S")
end

local function say(line)
	DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffClientProbe|r " .. line)
end

-- Text from the queue is shown as text: a doubled | cannot draw a link, a texture or a colour.
local function plain(s)
	return (tostring(s):gsub("|", "||"))
end
ns.plain = plain

local function version()
	local ok, v = pcall(C_AddOns.GetAddOnMetadata, ADDON, "Version")
	if not ok or type(v) ~= "string" or v:find("@", 1, true) then
		return ns.VERSION
	end
	return v
end

local function guard(where, fn, ...)
	local ok, err = pcall(fn, ...)
	if not ok then
		ns.lastError = { where = where, error = tostring(err), at = now() }
		say("internal error in " .. where .. ": " .. plain(err))
	end
	return ok
end

function ns.initDB(saved)
	local db = type(saved) == "table" and saved or {}
	db.format = ns.FORMAT
	db.settings = type(db.settings) == "table" and db.settings or {}
	for k, v in pairs(DEFAULTS) do
		if db.settings[k] == nil then
			db.settings[k] = v
		end
	end
	db.runs = type(db.runs) == "table" and db.runs or {}
	db.counters = type(db.counters) == "table" and db.counters or {}
	for _, k in ipairs({ "runs", "probes", "ok", "error", "secret", "blocked", "skipped" }) do
		db.counters[k] = tonumber(db.counters[k]) or 0
	end
	db.selftest = type(db.selftest) == "table" and db.selftest or {}
	ns.db = db
	ClientProbeDB = db
	return db
end

-- ---------------------------------------------------------------------------------------------------------
-- Runs on disk: ack, caps
-- ---------------------------------------------------------------------------------------------------------
function ns.applyAck(db, ack)
	local drop, removed = {}, 0
	for _, id in ipairs(ack or {}) do
		drop[id] = true
	end
	for i = #db.runs, 1, -1 do
		if drop[db.runs[i].queueId] then
			table.remove(db.runs, i)
			removed = removed + 1
		end
	end
	return removed
end

-- Drops the oldest runs until at most MAX_RUNS remain and their sizes add up to at most MAX_RUNS_BYTES.
function ns.pruneRuns(db, keep)
	local function total()
		local t = 0
		for _, r in ipairs(db.runs) do
			t = t + (tonumber(r.bytes) or 0)
		end
		return t
	end
	while #db.runs > 1 and (#db.runs > ns.MAX_RUNS or total() > ns.MAX_RUNS_BYTES) and db.runs[1] ~= keep do
		table.remove(db.runs, 1)
	end
end

-- ---------------------------------------------------------------------------------------------------------
-- Queue at load
-- ---------------------------------------------------------------------------------------------------------
local queue = { state = "none", loaded = false }
ns.queueState = queue

-- Reads ns.queue (set by Queue.lua), decides refused / none / awaiting-click / approved. Pure apart from db.
function ns.loadQueue(db, raw)
	for k in pairs(queue) do
		queue[k] = nil
	end
	queue.loaded = type(raw) == "table"
	queue.format = type(raw) == "table" and raw.format or nil
	queue.id = type(raw) == "table" and type(raw.id) == "string" and raw.id or nil
	local q, reason = QueueFile.check(raw)
	if not q then
		queue.state = "refused"
		queue.reason = reason
		db.refused = { queueId = queue.id, reason = reason, at = now() }
		return queue
	end
	db.refused = nil
	queue.q = q
	queue.acked = ns.applyAck(db, q.ack)
	if #q.probes == 0 and #q.actions == 0 and not q.watch then
		queue.state = "none"
		return queue
	end
	queue.text = QueueFile.canonical(q)
	queue.fingerprint = QueueFile.fingerprint(queue.text)
	local approved = type(db.approved) == "table" and db.approved.text == queue.text
	if approved and not db.settings.alwaysAsk then
		queue.state = "approved"
		queue.approval = "unchanged"
	else
		queue.state = "awaiting-click"
	end
	return queue
end

-- ---------------------------------------------------------------------------------------------------------
-- The run
-- ---------------------------------------------------------------------------------------------------------
local frame = CreateFrame("Frame")
local run -- the run in progress: { rec, env, phase, startAt, index, bytes, ... }
local enteredAt -- GetTime() of the first PLAYER_ENTERING_WORLD
local ranHere = false -- a run started in this session

local function restrictionsOn()
	local ok, v = pcall(C_CVar.GetCVar, RESTRICTION_CVAR)
	if ok and v == "1" then
		return true
	end
	if C_Secrets and C_Secrets.HasSecretRestrictions then
		local ok2, on = pcall(C_Secrets.HasSecretRestrictions)
		if ok2 and not ns.Serialize.isSecret(on) and on == true then
			return true
		end
	end
	return false
end

local function count(rec, status)
	rec.counts[status] = rec.counts[status] + 1
	ns.db.counters[status] = ns.db.counters[status] + 1
end

local function finish()
	local rec = run.rec
	for i = run.index, #run.q.probes do
		local p = run.q.probes[i]
		rec.probes[#rec.probes + 1] = { id = p.id, label = p.label, status = "skipped" }
		count(rec, "skipped")
	end
	if rec.counts.skipped > 0 and run.capHit then
		rec.problems = rec.problems or {}
		rec.problems[#rec.problems + 1] = ("Results reached 256 KiB. %d probes were skipped."):format(
			rec.counts.skipped
		)
	end
	rec.finishedAt = now()
	rec.bytes = run.bytes
	ns.pruneRuns(ns.db, rec)
	queue.state = "done"
	frame:SetScript("OnUpdate", nil)
	local c = rec.counts
	say(
		("%d probes ran: %d ok, %d error, %d secret, %d blocked, %d skipped. Results reach disk at the next /reload."):format(
			#rec.probes,
			c.ok,
			c.error,
			c.secret,
			c.blocked,
			c.skipped
		)
	)
	run = nil
end

local function preloadDone()
	local waiting = {}
	for _, id in ipairs(run.q.preload.items) do
		if not C_Item.IsItemDataCachedByID(id) then
			waiting[#waiting + 1] = "Item " .. id
		end
	end
	for _, id in ipairs(run.q.preload.spells) do
		if not C_Spell.IsSpellDataCached(id) then
			waiting[#waiting + 1] = "Spell " .. id
		end
	end
	return waiting
end

local function step()
	local t = GetTime()
	if run.stop then
		return finish()
	end
	if run.phase == "wait" then
		if t < run.startAt then
			return
		end
		for _, id in ipairs(run.q.preload.items) do
			C_Item.RequestLoadItemDataByID(id)
		end
		for _, id in ipairs(run.q.preload.spells) do
			C_Spell.RequestLoadSpellData(id)
		end
		run.phase, run.preloadUntil = "preload", t + ns.PRELOAD_WAIT
		return
	end
	if run.phase == "preload" then
		local waiting = preloadDone()
		if #waiting > 0 and t < run.preloadUntil then
			return
		end
		for _, w in ipairs(waiting) do
			run.rec.problems = run.rec.problems or {}
			run.rec.problems[#run.rec.problems + 1] = w .. " was not cached after 5 s. Its probe may return nil."
		end
		run.phase = "probes"
		run.rec.startedAt = now()
		return
	end
	if run.index > #run.q.probes then
		return finish()
	end
	local p = run.q.probes[run.index]
	run.index = run.index + 1
	-- A probe can return a value whose __tostring throws; the probe must still get a row and a count.
	local ok, res, size = pcall(Sandbox.runProbe, p, run.sandbox)
	if not ok then
		local why = (type(res) == "string" and not ns.Serialize.isSecret(res)) and res or "a value of unknown type"
		res = {
			id = p.id,
			label = p.label,
			status = "error",
			n = 0,
			values = {},
			error = "the result could not be stored: " .. (ns.Serialize.cut(why, 500)),
		}
		size = 600
	end
	run.bytes = run.bytes + size
	local rec = run.rec
	rec.probes[#rec.probes + 1] = res
	count(rec, res.status)
	ns.db.counters.probes = ns.db.counters.probes + 1
	if res.ms and res.ms > (rec.slowest.ms or -1) then
		rec.slowest = { id = res.id, ms = res.ms }
	end
	if run.bytes > ns.MAX_RUN_BYTES then
		run.stop, run.capHit = true, true
	end
end

function ns.startRun(approval)
	local q = queue.q
	local db = ns.db
	local rec = {
		queueId = q.id,
		fingerprint = queue.fingerprint,
		startedAt = now(),
		approval = approval,
		redacted = db.settings.redact and true or false,
		restrictions = restrictionsOn(),
		counts = {},
		slowest = {},
		ignoredFields = q.ignoredFields,
		probes = {},
	}
	for _, s in ipairs(STATUSES) do
		rec.counts[s] = 0
	end
	if q.watch then
		-- The record is filled until the session ends, so the reload that saves the run saves the watch too.
		-- An unchanged queue runs again at every load: its newest run takes over the counts of the run before.
		if ns.Watch then
			local prior
			for i = #db.runs, 1, -1 do
				local old = db.runs[i]
				if old.queueId == q.id and old.fingerprint == queue.fingerprint and type(old.watch) == "table" then
					prior, old.watch = old.watch, nil
					break
				end
			end
			rec.watch = ns.Watch.start(q.watch, prior)
			say("The party-signals watch is on until the next /reload. It stores counts and spell ids only.")
		else
			local line = "Watch.lua is not loaded. Restart the game client: a /reload does not load a new file."
			rec.watch = { error = line }
			rec.problems = { line }
			say(line)
		end
	end
	local sandbox = {}
	if db.settings.redact then
		sandbox.redact = Redact.build(Redact.collect())
	end
	sandbox.env = Sandbox.newEnv(sandbox)
	db.runs[#db.runs + 1] = rec
	db.counters.runs = db.counters.runs + 1
	ns.pruneRuns(db, rec)
	local base = enteredAt and (enteredAt + ns.START_DELAY) or GetTime()
	run = {
		q = q,
		rec = rec,
		sandbox = sandbox,
		phase = "wait",
		startAt = math.max(GetTime(), base + q.delay),
		index = 1,
		bytes = 0,
	}
	queue.state = "running"
	ranHere = true
	local shown -- refresh the panel only when the probe or the phase moved, not every frame of the wait
	frame:SetScript("OnUpdate", function()
		guard("run", step)
		local key = run and (run.phase .. run.index) or "done"
		if key ~= shown then
			shown = key
			ns.changed()
		end
	end)
end

-- ---------------------------------------------------------------------------------------------------------
-- Selftest
-- ---------------------------------------------------------------------------------------------------------
function ns.snapshot()
	local db = ns.db
	local build, buildNumber, _, interface = GetBuildInfo()
	local okR, cvar = pcall(C_CVar.GetCVar, RESTRICTION_CVAR)
	local okB, bug = pcall(C_AddOns.IsAddOnLoaded, "!BugGrabber")
	db.selftest = {
		version = version(),
		build = build .. "." .. tostring(buildNumber),
		interface = interface,
		project = WOW_PROJECT_ID,
		loadedAt = ns.loadedAt,
		savedAt = now(),
		queue = {
			loaded = queue.loaded,
			format = queue.format,
			id = queue.id,
			fingerprint = queue.fingerprint,
			state = queue.state,
			reason = queue.reason,
		},
		sandbox = {
			loadstring = type(loadstring) == "function",
			setfenv = type(setfenv) == "function",
			debugprofilestop = type(debugprofilestop) == "function",
			issecretvalue = type(issecretvalue) == "function",
			allowed = Sandbox.counts and Sandbox.counts.allowed,
			missing = Sandbox.counts and Sandbox.counts.missing,
		},
		counters = db.counters,
		restrictions = okR and cvar or nil,
		bugGrabber = okB and bug == true,
		redaction = db.settings.redact,
		lastError = ns.lastError,
	}
end

-- ---------------------------------------------------------------------------------------------------------
-- Slash commands (the panel's stand-in)
-- ---------------------------------------------------------------------------------------------------------
local function bugGrabberLoaded()
	local ok, loaded = pcall(C_AddOns.IsAddOnLoaded, "!BugGrabber")
	return ok and loaded == true
end

-- Everything the panel shows, read in one place. PanelModel turns it into sentences.
function ns.view()
	local db = ns.db
	local last = db.runs[#db.runs]
	local state = queue.state
	return {
		version = version(),
		state = state,
		q = queue.q,
		queueId = queue.id,
		fingerprint = queue.fingerprint,
		run = last,
		lastRun = last,
		runCount = #db.runs,
		rowsKey = state == "awaiting-click" and ("review:" .. tostring(queue.fingerprint)) or last,
		status = {
			state = state,
			probes = queue.q and #queue.q.probes or 0,
			index = run and run.index,
			total = run and #run.q.probes,
			savedRuns = #db.runs,
			ranHere = ranHere,
		},
		problems = {
			state = state,
			reason = queue.reason,
			bugGrabber = bugGrabberLoaded(),
			run = last,
			lastError = ns.lastError,
		},
		actions = {
			state = state,
			q = queue.q,
			inCombat = InCombatLockdown() == true,
			secretOn = ns.Actions.secretOn(),
			unsaved = ranHere,
			running = state == "running",
		},
	}
end

-- Tells the panel that something it shows changed. Cheap when the panel is closed.
function ns.changed()
	if ns.Panel and ns.Panel.isShown() then
		guard("panel", ns.Panel.refresh)
	end
end

local function statusLine()
	local line = ns.PanelModel.statusLine(ns.view().status)
	if queue.state == "awaiting-click" then
		line = line .. " /cprobe opens the panel."
	elseif queue.state == "refused" then
		line = ns.PanelModel.refusalLine(queue.reason)
	end
	return line
end

local function show()
	local q = queue.q
	if not q then
		return say(statusLine())
	end
	say(("Queue %s, fingerprint %s, %d probes:"):format(plain(q.id), queue.fingerprint or "-", #q.probes))
	if q.note then
		say('Note from the assistant: "' .. plain(q.note) .. '"')
	end
	say("Read the code. A loop that never ends freezes the game, and nothing can stop it once it runs.")
	for i, p in ipairs(q.probes) do
		say(("%d. [%s] %s"):format(i, plain(p.id), plain(p.label)))
		for line in (p.code .. "\n"):gmatch("([^\n]*)\n") do
			if line:find("%S") then
				DEFAULT_CHAT_FRAME:AddMessage("    |cffaaaaaa" .. plain(line) .. "|r")
			end
		end
	end
	if q.watch then
		for line in (ns.PanelModel.watchText(q.watch) .. "\n"):gmatch("([^\n]*)\n") do
			say(plain(line))
		end
	end
	for _, a in ipairs(q.actions) do
		local args, why = ns.Actions.validate(a)
		say(
			"Action request "
				.. plain(a.action)
				.. (a.reason and (': "' .. plain(a.reason) .. '"') or "")
				.. (args and " (a button on the panel)" or (" (refused: " .. why .. ")"))
		)
	end
end

local function setting(key, arg, words)
	if arg == "on" or arg == "off" then
		ns.setSetting(key, arg == "on")
	end
	say(words .. ": " .. (ns.db.settings[key] and "on" or "off"))
end

local COMMANDS = {}
function COMMANDS.status()
	say(statusLine())
	local last = ns.db.runs[#ns.db.runs]
	if last then
		local c = last.counts
		say(
			("Last run %s (%s): %d ok, %d error, %d secret, %d blocked, %d skipped; slowest %s %s ms."):format(
				plain(last.queueId),
				last.finishedAt or "unfinished",
				c.ok,
				c.error,
				c.secret,
				c.blocked,
				c.skipped,
				plain(last.slowest.id or "-"),
				tostring(last.slowest.ms or "-")
			)
		)
		local watching = ns.Watch and ns.Watch.summary(last.watch)
		if watching then
			say(plain(watching))
		end
	end
end
COMMANDS.show = show

-- The panel's buttons and the slash commands both end here. Only a click or a typed command calls them.
function ns.approve()
	if queue.state ~= "awaiting-click" then
		return say(statusLine())
	end
	ns.db.approved = { text = queue.text, fingerprint = queue.fingerprint, at = now() }
	say("Running " .. #queue.q.probes .. " probes.")
	ns.startRun("clicked")
	ns.changed()
end
function ns.discard()
	if queue.state == "awaiting-click" then
		queue.state = "discarded"
	end
	say(statusLine())
	ns.changed()
end
function ns.stop()
	if run then
		run.stop = true
		say("Stopping. The probes left are marked skipped.")
	else
		say(statusLine())
	end
end
function ns.clearResults()
	if run then
		return say("A run is in progress. Stop it first.")
	end
	ns.db.runs = {}
	-- The watch's record went with its run: counting on would fill a table nothing saves.
	if ns.Watch and ns.Watch.active() then
		ns.Watch.stop()
		say("Results cleared. The party-signals watch is off until the next reload.")
	else
		say("Results cleared.")
	end
	ns.changed()
end
function ns.setSetting(key, value)
	if DEFAULTS[key] == nil or type(value) ~= "boolean" then
		return
	end
	ns.db.settings[key] = value
	ns.changed()
end
-- The diagnostics block: fresh selftest, settings, the last run's counts and problems; redacted when the
-- setting is on. No probe code and no result values.
function ns.diagnosticsText()
	guard("snapshot", ns.snapshot)
	local redact = ns.db.settings.redact and Redact.build(Redact.collect()) or nil
	return ns.PanelModel.diagnostics(ns.db, ns.db.runs[#ns.db.runs], redact)
end
ns.guard = guard

-- An action button was clicked. The one entry point from the panel into Actions.perform: one click, one action.
function ns.action(name, args, fromRequest)
	local line = ns.Actions.perform(name, args, ns.view().actions, fromRequest)
	if line then
		say(plain(line))
	end
	ns.changed()
	return line
end

COMMANDS.run = ns.approve
COMMANDS.discard = ns.discard
COMMANDS.stop = ns.stop
COMMANDS.clear = ns.clearResults
function COMMANDS.panel()
	ns.Panel.toggle()
end
function COMMANDS.redact(arg)
	setting("redact", arg, "Redact names in results")
end
function COMMANDS.ask(arg)
	setting("alwaysAsk", arg, "Always ask before running")
end
function COMMANDS.login(arg)
	setting("openAtLogin", arg, "Show waiting queues at login")
end
function COMMANDS.help()
	say("/cprobe opens or closes the panel. Also: /cprobe status, show, run, discard, stop, clear,")
	say("redact on/off, ask on/off, login on/off.")
end

function ns.slash(msg)
	local cmd, arg = (msg or ""):lower():match("^%s*(%S*)%s*(%S*)")
	local fn = COMMANDS[cmd ~= "" and cmd or "panel"] or COMMANDS.help
	guard("slash", fn, arg)
end

SLASH_CLIENTPROBE1 = "/clientprobe"
SLASH_CLIENTPROBE2 = "/cprobe"
SlashCmdList.CLIENTPROBE = ns.slash

-- ---------------------------------------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------------------------------------
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_LOGIN")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("PLAYER_LOGOUT")
-- The action buttons follow combat (reload and open-panel are disabled in it) and the secret test CVar.
frame:RegisterEvent("PLAYER_REGEN_DISABLED")
frame:RegisterEvent("PLAYER_REGEN_ENABLED")
frame:RegisterEvent("CVAR_UPDATE")
frame:SetScript("OnEvent", function(_, event, arg1)
	if event == "ADDON_LOADED" and arg1 == ADDON then
		ns.loadedAt = now()
		ns.initDB(ClientProbeDB)
		guard("sandbox", Sandbox.build)
		guard("queue", ns.loadQueue, ns.db, ns.queue)
	elseif event == "PLAYER_LOGIN" then
		guard("snapshot", ns.snapshot)
		if queue.state == "refused" then
			say(statusLine())
		elseif queue.state == "awaiting-click" and ns.db.settings.openAtLogin then
			say(statusLine())
			guard("panel", ns.Panel.show)
		end
	elseif event == "PLAYER_ENTERING_WORLD" then
		if not enteredAt then
			enteredAt = GetTime()
			if queue.state == "approved" then
				guard("run", ns.startRun, queue.approval)
			end
		end
	elseif event == "PLAYER_REGEN_DISABLED" or event == "PLAYER_REGEN_ENABLED" then
		ns.changed()
	elseif event == "CVAR_UPDATE" then
		if arg1 == ns.Actions.SECRET_CVAR then
			ns.changed()
		end
	elseif event == "PLAYER_LOGOUT" then
		guard("snapshot", ns.snapshot)
	end
end)
