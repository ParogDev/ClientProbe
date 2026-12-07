-- Turns what a probe returned into plain data that SavedVariables can hold and an assistant can read.
-- A secret value never gets past isSecret: it is checked before any other operation, table keys included.
local _, ns = ...

local Serialize = {}
ns.Serialize = Serialize

Serialize.MAX_DEPTH = 6
Serialize.MAX_KEYS = 200
Serialize.MAX_STRING = 2048
Serialize.SECRET = "in instance or encounter"

local HUGE = math.huge

-- True when the client marks v as secret. Outside Forever (busted) the functions are absent and nothing is secret.
function Serialize.isSecret(v)
	local isv = _G.issecretvalue
	if isv and isv(v) then
		return true
	end
	if type(v) == "table" and _G.issecrettable then
		local ok, secret = pcall(_G.issecrettable, v)
		return ok and secret == true
	end
	return false
end
local isSecret = Serialize.isSecret

-- Cuts s to at most max bytes without splitting a UTF-8 character.
function Serialize.cut(s, max)
	if #s <= max then
		return s, false
	end
	local stop = max
	while stop > 0 do
		local b = s:byte(stop + 1)
		if not b or b < 0x80 or b >= 0xC0 then
			break -- the next byte starts a character, so cutting here is clean
		end
		stop = stop - 1
	end
	return s:sub(1, stop), true
end

local function secretMarker(ctx)
	ctx.secret = true
	return { __t = "secret", why = Serialize.SECRET }
end

local function addSize(ctx, n)
	ctx.size = ctx.size + n
	if ctx.limit and ctx.size > ctx.limit then
		ctx.over = true
		ctx.truncated = true
	end
end

local function encodeString(s, ctx)
	if ctx.redact then
		s = ctx.redact(s)
	end
	local cutS, wasCut = Serialize.cut(s, Serialize.MAX_STRING)
	if wasCut then
		ctx.truncated = true
	end
	addSize(ctx, #cutS + 4)
	return cutS
end

local encode

local function isFrame(t)
	return type(rawget(t, 0)) == "userdata"
end

local function secretKey(ctx)
	ctx.secret = true
	ctx.secretKeys = (ctx.secretKeys or 0) + 1
	return "<secret key " .. ctx.secretKeys .. ">"
end

local function encodeKey(k, ctx)
	if isSecret(k) then
		return secretKey(ctx)
	end
	local kt = type(k)
	if kt == "number" then
		if k ~= k or k == HUGE or k == -HUGE then
			return tostring(k)
		end
		return k
	elseif kt == "string" then
		return encodeString(k, ctx)
	end
	-- A table key's __tostring can return a secret: check the text before it is stored.
	local text = tostring(k)
	if isSecret(text) then
		return secretKey(ctx)
	end
	return encodeString(text, ctx)
end

local function encodeTable(t, ctx, depth, path)
	if depth > Serialize.MAX_DEPTH then
		ctx.truncated = true
		return { __t = "depth" }
	end
	if path[t] then
		return { __t = "cycle" }
	end
	if isFrame(t) then
		return { __t = "frame" }
	end
	path[t] = true
	local out, count, more = {}, 0, 0
	for k, v in next, t do
		if ctx.over or count >= Serialize.MAX_KEYS then
			more = more + 1
		else
			count = count + 1
			local key = encodeKey(k, ctx)
			addSize(ctx, 4)
			out[key] = encode(v, ctx, depth + 1, path)
		end
	end
	path[t] = nil
	if more > 0 then
		out.__more = more
		ctx.truncated = true
	end
	return out
end

-- Encodes one value. ctx: { size = 0, limit = bytes or nil, redact = fn or nil }; encode sets ctx.secret,
-- ctx.truncated and ctx.over (the size limit was passed).
function encode(v, ctx, depth, path)
	if isSecret(v) then
		return secretMarker(ctx)
	end
	local vt = type(v)
	if vt == "nil" then
		addSize(ctx, 12)
		return { __t = "nil" }
	elseif vt == "boolean" then
		addSize(ctx, 6)
		return v
	elseif vt == "number" then
		addSize(ctx, 12)
		if v ~= v then
			return { __t = "number", v = "nan" }
		elseif v == HUGE then
			return { __t = "number", v = "inf" }
		elseif v == -HUGE then
			return { __t = "number", v = "-inf" }
		end
		return v
	elseif vt == "string" then
		return encodeString(v, ctx)
	elseif vt == "table" then
		addSize(ctx, 4)
		return encodeTable(v, ctx, depth or 1, path or {})
	elseif vt == "function" then
		addSize(ctx, 20)
		return { __t = "function" }
	end
	addSize(ctx, 20)
	return { __t = vt == "userdata" and "userdata" or vt }
end
Serialize.encode = encode

-- Encodes the values packed[from..to] as a list. A value after the size limit becomes { __t = "cut" }.
function Serialize.list(packed, from, to, ctx)
	local out = {}
	for i = from, to do
		if ctx.over then
			out[#out + 1] = { __t = "cut" }
		else
			out[#out + 1] = encode(packed[i], ctx, 1, {})
		end
	end
	return out
end
