local mock = require("tests.wow_mock")

local ns, S

local function enc(v, ctx)
	ctx = ctx or { size = 0 }
	return S.encode(v, ctx, 1, {}), ctx
end

describe("serialiser", function()
	before_each(function()
		ns = mock.load()
		S = ns.Serialize
	end)

	it("keeps nil positions in a return list", function()
		local ctx = { size = 0 }
		local out = S.list({ n = 3, 1, nil, "x" }, 1, 3, ctx)
		assert.are.same({ 1, { __t = "nil" }, "x" }, out)
	end)

	it("encodes NaN and infinities as tagged tables", function()
		assert.are.same({ __t = "number", v = "nan" }, (enc(0 / 0)))
		assert.are.same({ __t = "number", v = "inf" }, (enc(math.huge)))
		assert.are.same({ __t = "number", v = "-inf" }, (enc(-math.huge)))
	end)

	it("tags functions, userdata and frames without reading them", function()
		assert.are.same({ __t = "function" }, (enc(print)))
		assert.are.same({ __t = "userdata" }, (enc(newproxy())))
		local frame = setmetatable({ [0] = newproxy() }, {
			__index = function()
				error("the serialiser read a frame field")
			end,
		})
		assert.are.same({ __t = "frame" }, (enc(frame)))
	end)

	it("marks cycles on the current path, and repeats a table seen on another path", function()
		local t = {}
		t.self = t
		assert.are.same({ self = { __t = "cycle" } }, (enc(t)))
		local shared = { 1 }
		assert.are.same({ a = { 1 }, b = { 1 } }, (enc({ a = shared, b = shared })))
	end)

	it("stops at depth 6", function()
		local deep = { { { { { { { "seven" } } } } } } }
		local out, ctx = enc(deep)
		local node = out
		for _ = 1, 6 do
			node = node[1]
		end
		assert.are.same({ __t = "depth" }, node)
		assert.is_true(ctx.truncated)
	end)

	it("keeps 200 keys and counts the rest in __more", function()
		local t = {}
		for i = 1, 250 do
			t["k" .. i] = i
		end
		local out, ctx = enc(t)
		assert.are.equal(50, out.__more)
		local n = 0
		for k in pairs(out) do
			if k ~= "__more" then
				n = n + 1
			end
		end
		assert.are.equal(200, n)
		assert.is_true(ctx.truncated)
	end)

	it("cuts strings at 2 KiB without splitting a character", function()
		local out, ctx = enc(string.rep("a", 2047) .. "\195\169xyz")
		assert.are.equal(2047, #out)
		assert.is_true(ctx.truncated)
	end)

	it("turns odd keys into strings", function()
		local out = enc({ [true] = 1, [math.huge] = 2, [1.5] = 3 })
		assert.are.equal(1, out["true"])
		assert.are.equal(2, out["inf"])
		assert.are.equal(3, out[1.5])
	end)

	it("stops adding at the size limit and cuts later values", function()
		local ctx = { size = 0, limit = 100 }
		local out = S.list({ n = 2, string.rep("x", 200), "after" }, 1, 2, ctx)
		assert.is_true(ctx.truncated)
		assert.are.same({ __t = "cut" }, out[2])
	end)

	it("stores secret values and secret keys as markers, never the value", function()
		local secret = mock.secret("hp")
		local out, ctx = enc({ hp = secret, [mock.secret("k")] = 1 })
		assert.is_true(ctx.secret)
		assert.are.same({ __t = "secret", why = "in instance or encounter" }, out.hp)
		assert.are.equal(1, out["<secret key 1>"])
	end)

	it("never stores a secret that a key's __tostring returns", function()
		local token = mock.secret("k")
		local key = setmetatable({}, {
			__tostring = function()
				return token
			end,
		})
		local out, ctx = enc({ [key] = 1 })
		assert.is_true(ctx.secret)
		assert.are.equal(1, out["<secret key 1>"])
	end)

	it("redacts strings and keys", function()
		local ctx = {
			size = 0,
			redact = function(s)
				return (s:gsub("Bob", "<player>"))
			end,
		}
		local out = enc({ Bob = "hi Bob" }, ctx)
		assert.are.same({ ["<player>"] = "hi <player>" }, out)
	end)
end)
