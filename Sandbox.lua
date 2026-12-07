-- The read-only environment a probe runs in, and the run of one probe. The chunk never sees _G, the addon's
-- namespace or ClientProbeDB: every global it names is resolved here, through the denylist (Data/Deny.lua),
-- then the allowlist (Data/Allow.lua). A name that exists but is not allowed resolves to a stub that raises
-- "blocked: <name> is not on the read allowlist", so the assistant learns the exact name.
local _, ns = ...

local Serialize = ns.Serialize

local Sandbox = {}
ns.Sandbox = Sandbox

Sandbox.MAX_REP = 65536
Sandbox.MAX_LOG_LINES = 20
Sandbox.MAX_LOG_CHARS = 200
Sandbox.MAX_RESULT = 16384

local BASE = {
	"type",
	"tostring",
	"tonumber",
	"select",
	"next",
	"pairs",
	"ipairs",
	"unpack",
	"pcall",
	"xpcall",
	"error",
	"assert",
	"rawget",
	"rawequal",
	"setmetatable",
	"date",
	"time",
	"GetTime",
	"debugprofilestop",
	"GetTimePreciseSec",
	"issecretvalue",
	"canaccessvalue",
}

-- Pure helpers the client puts in _G next to the Lua libraries (LuaAPI in GlobalAPI.lua).
local EXTRAS = {
	"format",
	"strsplit",
	"strjoin",
	"strtrim",
	"strsub",
	"strlen",
	"strlower",
	"strupper",
	"strfind",
	"strmatch",
	"strbyte",
	"strchar",
	"strrev",
	"strlenutf8",
	"strcmputf8i",
	"gsub",
	"gmatch",
	"floor",
	"ceil",
	"abs",
	"min",
	"max",
	"sqrt",
	"exp",
	"log",
	"log10",
	"sin",
	"cos",
	"tan",
	"deg",
	"rad",
	"random",
	"fastrandom",
	"tinsert",
	"tremove",
	"wipe",
	"sort",
	"tContains",
	"tIndexOf",
	"CountTable",
	"GetKeysArray",
	"GetValuesArray",
	"Clamp",
	"Round",
	"Lerp",
	"Saturate",
	"Sign",
	"TableIsEmpty",
}

local LIBRARIES = { "string", "table", "math", "bit" }

-- Denial reason for a full name ("C_ChatInfo.SendChatMessage", "BNGetInfo"), or nil.
function Sandbox.denied(name)
	local space = name:match("^([^.]+)%.")
	for _, row in ipairs(ns.Deny) do
		for _, n in ipairs(row.names or {}) do
			if n == name then
				return row.id
			end
		end
		for _, n in ipairs(row.namespaces or {}) do
			if n == name or n == space then
				return row.id
			end
		end
		if not space then
			for _, p in ipairs(row.prefixes or {}) do
				if name:sub(1, #p) == p then
					return row.id
				end
			end
		end
	end
	return nil
end

-- Builds the allow set from ns.Allow against G (the real _G by default). Returns counts for the selftest.
function Sandbox.build(G)
	G = G or _G
	Sandbox.G = G
	local allow, spaces, total, missing = {}, {}, 0, 0
	for _, name in ipairs(ns.Allow or {}) do
		if not Sandbox.denied(name) then
			total = total + 1
			allow[name] = true
			local space, fn = name:match("^([^.]+)%.(.+)$")
			local tbl = space and G[space]
			if space then
				spaces[space] = true
			end
			if
				(space and not (type(tbl) == "table" and type(tbl[fn]) == "function"))
				or (not space and type(G[name]) ~= "function")
			then
				missing = missing + 1
			end
		end
	end
	-- Namespaces that hold a denied name: blocked by name even where the client lacks the namespace.
	local denyRoots = {}
	for _, row in ipairs(ns.Deny) do
		for _, n in ipairs(row.names or {}) do
			local root = n:match("^([^.]+)%.")
			if root then
				denyRoots[root] = true
			end
		end
	end
	Sandbox.allow, Sandbox.spaces, Sandbox.denyRoots = allow, spaces, denyRoots
	Sandbox.counts = { allowed = total, missing = missing }
	return Sandbox.counts
end

local function blockedMessage(name)
	return "blocked: " .. name .. " is not on the read allowlist"
end

local function readOnly()
	error("the sandbox is read-only", 2)
end

-- run: { onBlocked = fn(name), onPrint = fn(line) }. Returns a fresh environment for one run.
function Sandbox.newEnv(run)
	local G = Sandbox.G or _G
	if not Sandbox.allow then
		Sandbox.build(G)
	end
	local stubs = {}

	local function stub(name)
		if stubs[name] then
			return stubs[name]
		end
		local s = setmetatable({}, {
			__index = function(_, k)
				return stub(name .. "." .. (type(k) == "string" and not Serialize.isSecret(k) and k or "?"))
			end,
			__newindex = readOnly,
			__call = function()
				if run.onBlocked then
					run.onBlocked(name)
				end
				error(blockedMessage(name), 0)
			end,
			__metatable = false,
		})
		stubs[name] = s
		return s
	end

	local function space(spaceName)
		local real = G[spaceName]
		return setmetatable({}, {
			__index = function(_, k)
				if type(k) ~= "string" then
					return nil
				end
				local full = spaceName .. "." .. k
				if Sandbox.denied(full) then
					return stub(full)
				end
				local v = real[k]
				if Sandbox.allow[full] and type(v) == "function" then
					return v
				end
				if v ~= nil then
					return stub(full)
				end
				return nil
			end,
			__newindex = readOnly,
			__metatable = false,
		})
	end

	local function copy(t, seen)
		seen = seen or {}
		if seen[t] then
			return seen[t]
		end
		local out = {}
		seen[t] = out
		for k, v in pairs(t) do
			out[k] = type(v) == "table" and copy(v, seen) or v
		end
		return out
	end

	local fixed = {}
	for _, name in ipairs(BASE) do
		fixed[name] = G[name]
	end
	for _, name in ipairs(EXTRAS) do
		if type(G[name]) == "function" then
			fixed[name] = G[name]
		end
	end
	for _, lib in ipairs(LIBRARIES) do
		if type(G[lib]) == "table" then
			fixed[lib] = copy(G[lib])
		end
	end
	local realRep = G.string.rep
	local function rep(s, n, ...)
		if type(s) == "string" and type(n) == "number" and #s * n > Sandbox.MAX_REP then
			error("string.rep: result over 64 KiB", 2)
		end
		return realRep(s, n, ...)
	end
	fixed.string.rep, fixed.string.dump = rep, nil
	if G.strrep then
		fixed.strrep = rep
	end
	local realGetmetatable = G.getmetatable
	fixed.getmetatable = function(v)
		if type(v) == "table" then
			return realGetmetatable(v)
		end
		return nil
	end
	fixed.print = function(...)
		local parts = {}
		for i = 1, select("#", ...) do
			local v = select(i, ...)
			local s = Serialize.isSecret(v) and "<secret>" or tostring(v)
			parts[i] = Serialize.isSecret(s) and "<secret>" or s
		end
		if run.onPrint then
			run.onPrint(table.concat(parts, " "))
		end
	end
	local enumCopies = {}
	fixed.Enum = setmetatable({}, {
		__index = function(_, k)
			local real = type(G.Enum) == "table" and G.Enum[k]
			if type(real) == "table" then
				enumCopies[k] = enumCopies[k] or copy(real)
				return enumCopies[k]
			end
			return real or nil
		end,
		__newindex = readOnly,
		__metatable = false,
	})

	local spaces = {}
	return setmetatable({}, {
		__index = function(_, k)
			if fixed[k] ~= nil then
				return fixed[k]
			end
			if type(k) ~= "string" then
				return nil
			end
			if Sandbox.denied(k) then
				return stub(k)
			end
			local v = G[k]
			if Sandbox.allow[k] and type(v) == "function" then
				return v
			end
			if Sandbox.spaces[k] and type(v) == "table" then
				spaces[k] = spaces[k] or space(k)
				return spaces[k]
			end
			if v == nil then
				return Sandbox.denyRoots[k] and stub(k) or nil
			end
			if Serialize.isSecret(v) then
				return nil
			end
			local vt = type(v)
			if vt == "string" or vt == "number" or vt == "boolean" then
				return v
			end
			return stub(k)
		end,
		__metatable = false,
	})
end

local function pack(...)
	return { n = select("#", ...), ... }
end

local function round2(x)
	return math.floor(x * 100 + 0.5) / 100
end

-- Runs one probe ({ id, label, code }) in env. run: { env, redact = fn or nil } plus the hooks newEnv uses.
-- Returns the probe result for SavedVariables and its estimated size in bytes.
function Sandbox.runProbe(probe, run)
	local rec = { id = probe.id, label = probe.label }
	local log, blocked, lines = {}, nil, 0
	local redact = run.redact or function(s)
		return s
	end
	run.onBlocked = function(name)
		blocked = blocked or name
	end
	run.onPrint = function(line)
		lines = lines + 1
		if lines <= Sandbox.MAX_LOG_LINES then
			log[#log + 1] = (Serialize.cut(redact(line), Sandbox.MAX_LOG_CHARS))
		end
	end

	local fn, compileErr = loadstring(probe.code, "probe:" .. probe.id)
	if not fn then
		rec.status, rec.n, rec.values = "error", 0, {}
		rec.error = (Serialize.cut(redact(tostring(compileErr)), Serialize.MAX_STRING))
		return rec, 64 + #rec.error
	end
	setfenv(fn, run.env)
	local clock = _G.debugprofilestop
	local t0 = clock()
	local out = pack(pcall(fn))
	rec.ms = round2(clock() - t0)

	if not out[1] then
		local err = out[2]
		rec.n, rec.values = 0, {}
		if Serialize.isSecret(err) then
			rec.status, rec.error = "secret", "secret error message"
		elseif blocked and type(err) == "string" and err:sub(1, 9) == "blocked: " then
			rec.status, rec.error = "blocked", blockedMessage(blocked)
		else
			-- An error object's __tostring can return a secret: check the text too, as print does.
			local text = tostring(err)
			if Serialize.isSecret(text) then
				rec.status, rec.error = "secret", "secret error message"
			else
				rec.status = "error"
				rec.error = (Serialize.cut(redact(text), Serialize.MAX_STRING))
			end
		end
	else
		local ctx = { size = 0, limit = Sandbox.MAX_RESULT, redact = run.redact }
		rec.n = out.n - 1
		rec.values = Serialize.list(out, 2, out.n, ctx)
		rec.status = ctx.secret and "secret" or "ok"
		if ctx.truncated then
			rec.truncated = true
		end
		if blocked then
			rec.problems = { "the probe caught a blocked call: " .. blockedMessage(blocked) }
		end
		rec.size = ctx.size
	end
	if lines > 0 then
		rec.log = log
		if lines > Sandbox.MAX_LOG_LINES then
			rec.log[#rec.log + 1] = (lines - Sandbox.MAX_LOG_LINES) .. " more lines not kept"
		end
	end
	local size = (rec.size or 0) + 64 + #(rec.error or "")
	for _, l in ipairs(log) do
		size = size + #l
	end
	rec.size = nil
	return rec, size
end
