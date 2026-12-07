-- Replaces the player's names, other players' names and player GUIDs in result text before it is stored.
-- Names are matched as whole words, so a three-letter name does not eat parts of other words.
local _, ns = ...

local Redact = {}
ns.Redact = Redact

local function isWordByte(b)
	return b
		and (
			(b >= 48 and b <= 57) -- 0-9
			or (b >= 65 and b <= 90) -- A-Z
			or (b >= 97 and b <= 122) -- a-z
			or b == 95 -- _
			or b >= 128 -- any byte of a multi-byte UTF-8 character
		)
end

local function replaceWord(s, word, tag)
	local out, pos = {}, 1
	while true do
		local i, j = s:find(word, pos, true)
		if not i then
			break
		end
		if not isWordByte(s:byte(i - 1)) and not isWordByte(s:byte(j + 1)) then
			out[#out + 1] = s:sub(pos, i - 1)
			out[#out + 1] = tag
		else
			out[#out + 1] = s:sub(pos, j)
		end
		pos = j + 1
	end
	if #out == 0 then
		return s
	end
	out[#out + 1] = s:sub(pos)
	return table.concat(out)
end

-- entries: list of { word = "Name", tag = "<player>" }. Returns a function(s) -> redacted s.
-- Longer words go first, so "Some Realm" is replaced before "Some".
function Redact.build(entries)
	local list = {}
	for _, e in ipairs(entries) do
		if type(e.word) == "string" and #e.word >= 2 then
			list[#list + 1] = e
		end
	end
	table.sort(list, function(a, b)
		return #a.word > #b.word
	end)
	return function(s)
		s = s:gsub("Player%-%d+%-%x+", "<player-guid>")
		for _, e in ipairs(list) do
			s = replaceWord(s, e.word, e.tag)
		end
		return s
	end
end

local function readName(fn, ...)
	if type(fn) ~= "function" then
		return nil
	end
	local ok, name = pcall(fn, ...)
	if not ok or name == nil or ns.Serialize.isSecret(name) or type(name) ~= "string" or name == "" then
		return nil
	end
	return name
end

local OTHER_UNITS = { "target", "focus", "mouseover" }
for i = 1, 4 do
	OTHER_UNITS[#OTHER_UNITS + 1] = "party" .. i
end
for i = 1, 40 do
	OTHER_UNITS[#OTHER_UNITS + 1] = "raid" .. i
end

-- Reads the names to hide from the client, when a run starts. Secret names are skipped (the client hides them).
function Redact.collect()
	local entries = {}
	local player = readName(_G.UnitName, "player")
	local function add(word, tag)
		if word then
			entries[#entries + 1] = { word = word, tag = tag }
		end
	end
	add(player, "<player>")
	add(readName(_G.GetRealmName), "<realm>")
	add(readName(_G.GetNormalizedRealmName), "<realm>")
	add(readName(_G.GetGuildInfo, "player"), "<guild>")
	local seen, n = {}, 0
	if player then
		seen[player] = true
	end
	for _, unit in ipairs(OTHER_UNITS) do
		local name = readName(_G.UnitName, unit)
		if name and not seen[name] then
			seen[name] = true
			n = n + 1
			add(name, "<name:" .. n .. ">")
		end
	end
	return entries
end
