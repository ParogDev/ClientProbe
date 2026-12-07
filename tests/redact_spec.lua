local mock = require("tests.wow_mock")

local ns

describe("redaction", function()
	before_each(function()
		ns = mock.load()
	end)

	it("replaces names as whole words only", function()
		local r = ns.Redact.build({ { word = "Ann", tag = "<player>" } })
		assert.are.equal("<player> sold Annual Planner to <player>.", r("Ann sold Annual Planner to Ann."))
		assert.are.equal("Joanna", r("Joanna"))
	end)

	it("treats accented letters as part of a word", function()
		local r = ns.Redact.build({ { word = "Zo", tag = "<player>" } })
		assert.are.equal("Zo\195\171", r("Zo\195\171"))
		local r2 = ns.Redact.build({ { word = "Zo\195\171", tag = "<player>" } })
		assert.are.equal("hi <player>!", r2("hi Zo\195\171!"))
	end)

	it("replaces player GUIDs", function()
		local r = ns.Redact.build({})
		assert.are.equal("guid <player-guid> end", r("guid Player-4372-0ABCDEF1 end"))
	end)

	it("replaces longer names first", function()
		local r = ns.Redact.build({ { word = "Test", tag = "<a>" }, { word = "Test Realm", tag = "<realm>" } })
		assert.are.equal("<realm> and <a>", r("Test Realm and Test"))
	end)

	it("collects the player, realm, guild and other units, skipping secret names", function()
		mock.units.target = "Othername"
		mock.units.focus = mock.secret("name")
		mock.units.party1 = "Othername"
		_G.GetGuildInfo = function()
			return "Some Guild"
		end
		local r = ns.Redact.build(ns.Redact.collect())
		assert.are.equal(
			"<player> of <realm> (<realm>) in <guild> met <name:1>",
			r("Testchar of Test Realm (TestRealm) in Some Guild met Othername")
		)
	end)
end)
