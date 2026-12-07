-- The panel: one movable frame made of the addon's own widgets. It never touches a Blizzard frame: it only
-- creates frames of its own (some from Blizzard templates) under UIParent. What it says comes from PanelModel;
-- what its buttons do goes through the ns functions Core.lua defines (approve, discard, stop, clearResults).
local _, ns = ...

local Model = ns.PanelModel

local Panel = {}
ns.Panel = Panel

local WIDTH, HEIGHT = 600, 560
local PAD = 14
local ROW_TITLE = 18

local frame, rows, expanded = nil, {}, {}
local ui = {}

local function fontString(parent, fontObject, width)
	local fs = parent:CreateFontString(nil, "OVERLAY", fontObject)
	fs:SetJustifyH("LEFT")
	fs:SetJustifyV("TOP")
	fs:SetWordWrap(true)
	if width then
		fs:SetWidth(width)
	end
	return fs
end

local function button(parent, text, width, onClick)
	local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetSize(width, 22)
	b:SetText(text)
	b:SetScript("OnClick", function()
		ns.guard("panel button", onClick)
	end)
	return b
end

local function savePosition()
	local point, _, relPoint, x, y = frame:GetPoint(1)
	ns.db.panel = { point = point, relPoint = relPoint, x = x, y = y }
end

local function restorePosition()
	frame:ClearAllPoints()
	local p = type(ns.db.panel) == "table" and ns.db.panel or nil
	if p and type(p.point) == "string" and tonumber(p.x) and tonumber(p.y) then
		frame:SetPoint(p.point, UIParent, type(p.relPoint) == "string" and p.relPoint or p.point, p.x, p.y)
	else
		frame:SetPoint("CENTER", UIParent, "CENTER", 0, 40)
	end
end

-- ---------------------------------------------------------------------------------------------------------
-- Probe rows
-- ---------------------------------------------------------------------------------------------------------
local function rowClicked(row)
	if row.data and not row.data.review then
		expanded[row.index] = not expanded[row.index]
		Panel.refresh()
	end
end

local function getRow(i)
	local row = rows[i]
	if row then
		return row
	end
	row = CreateFrame("Button", nil, ui.content)
	row.index = i
	row.title = fontString(row, "GameFontHighlight")
	row.title:SetPoint("TOPLEFT", 4, -2)
	row.title:SetPoint("RIGHT", row, "RIGHT", -150, 0)
	row.title:SetWordWrap(false)
	row.status = fontString(row, "GameFontHighlightSmall")
	row.status:SetPoint("TOPRIGHT", -4, -3)
	row.status:SetJustifyH("RIGHT")
	row.body = fontString(row, "GameFontHighlightSmall")
	row.body:SetPoint("TOPLEFT", 18, -ROW_TITLE - 2)
	row.body:SetPoint("RIGHT", row, "RIGHT", -4, 0)
	row.body:SetTextColor(0.8, 0.8, 0.8)
	row.hl = row:CreateTexture(nil, "BACKGROUND")
	row.hl:SetAllPoints()
	row.hl:SetColorTexture(1, 1, 1, 0.04)
	row:SetScript("OnClick", function(self)
		ns.guard("panel row", rowClicked, self)
	end)
	rows[i] = row
	return row
end

local function layoutRows(list)
	local width = ui.scroll:GetWidth()
	ui.content:SetWidth(width)
	local y = 0
	for i, data in ipairs(list) do
		local row = getRow(i)
		row.data = data
		row:ClearAllPoints()
		row:SetPoint("TOPLEFT", ui.content, "TOPLEFT", 0, -y)
		row:SetWidth(width)
		row.title:SetText(data.title)
		if data.review then
			row.status:SetText("")
		else
			row.status:SetText(Model.statusTag(data.status or "waiting", data.ms) .. (data.res and "  +" or ""))
		end
		local body
		if data.review then
			body = data.body
		elseif expanded[i] and data.res then
			body = Model.detail(data.res)
		end
		local h = ROW_TITLE
		if body and body ~= "" then
			row.body:SetWidth(width - 22)
			row.body:SetText(body)
			row.body:Show()
			h = h + row.body:GetStringHeight() + 8
		else
			row.body:SetText("")
			row.body:Hide()
		end
		row.hl:SetShown(i % 2 == 0)
		row:SetHeight(h)
		row:Show()
		y = y + h + 2
	end
	for i = #list + 1, #rows do
		rows[i]:Hide()
		rows[i].data = nil
	end
	ui.content:SetHeight(math.max(y, 1))
end

-- ---------------------------------------------------------------------------------------------------------
-- Diagnostics box
-- ---------------------------------------------------------------------------------------------------------
local diag

local function showDiagnostics(text)
	if not diag then
		diag = CreateFrame("Frame", nil, UIParent, "BasicFrameTemplateWithInset")
		diag:SetSize(520, 380)
		diag:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
		diag:SetFrameStrata("DIALOG")
		diag:SetToplevel(true)
		diag:EnableMouse(true)
		diag.title = fontString(diag, "GameFontNormal")
		diag.title:SetPoint("TOP", 0, -5)
		diag.title:SetText("ClientProbe diagnostics")
		diag.hint = fontString(diag, "GameFontHighlightSmall", 490)
		diag.hint:SetPoint("TOPLEFT", PAD, -30)
		local scroll = CreateFrame("ScrollFrame", nil, diag, "ScrollFrameTemplate")
		scroll:SetPoint("TOPLEFT", PAD, -62)
		scroll:SetPoint("BOTTOMRIGHT", -30, PAD)
		local edit = CreateFrame("EditBox", nil, scroll)
		edit:SetMultiLine(true)
		edit:SetAutoFocus(false)
		edit:SetFontObject("GameFontHighlightSmall")
		edit:SetWidth(470)
		edit:SetScript("OnEscapePressed", function(self)
			self:ClearFocus()
		end)
		edit:SetScript("OnTextChanged", function(self, user)
			if user then
				self:SetText(diag.text or "")
				self:HighlightText()
			end
		end)
		scroll:SetScrollChild(edit)
		diag.edit = edit
	end
	diag.text = text
	-- CopyToClipboard is protected on Forever (HasRestrictions): an addon's call is forbidden and logged as taint
	-- even from a click, and pcall does not see it fail. So the text is only selected for the player's Ctrl+C.
	diag.hint:SetText("The text below is selected. Press Ctrl+C to copy it.")
	diag.edit:SetText(text)
	diag:Show()
	diag.edit:SetFocus()
	diag.edit:HighlightText()
end

-- ---------------------------------------------------------------------------------------------------------
-- Action buttons
-- ---------------------------------------------------------------------------------------------------------
local ACTION_ROW = 24
local requestRows = {}

-- A button that runs the action its data names, once per click. data comes from Actions.fixed/requestRows.
local function actionButton(parent, width)
	local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
	b:SetSize(width, 22)
	b:SetScript("OnClick", function(self)
		local d = self.data
		if d and d.enabled then
			ns.guard("action " .. d.name, ns.action, d.name, d.args, d.fromRequest == true)
		end
	end)
	return b
end

local function applyButton(b, d)
	b.data = d
	b:SetText(d.label)
	b:SetEnabled(d.enabled)
end

local function getRequestRow(i)
	local row = requestRows[i]
	if row then
		return row
	end
	row = {}
	row.button = actionButton(ui.actions, 200)
	row.text = fontString(ui.actions, "GameFontHighlightSmall", WIDTH - 2 * PAD - 208)
	-- Text hangs from the button's top right, so a wrapped reason grows downward into the height the row
	-- reserves (the row's button sits at the top of that height).
	row.text:SetPoint("TOPLEFT", row.button, "TOPRIGHT", 8, -4)
	row.refusal = fontString(ui.actions, "GameFontRedSmall", WIDTH - 2 * PAD)
	requestRows[i] = row
	return row
end

-- ctx: view().actions. Lays out bottom up: fixed row, its note, then the requests in reverse, then their title.
local function layoutActions(ctx)
	local Actions = ns.Actions
	local notes = {}
	for i, d in ipairs(Actions.fixed(ctx)) do
		applyButton(ui.fixed[i], d)
		if d.note and d.enabled then
			notes[#notes + 1] = d.note
		end
	end
	local y = ACTION_ROW + 2
	ui.fixedNote:SetText(table.concat(notes, "\n"))
	ui.fixedNote:SetShown(#notes > 0)
	if #notes > 0 then
		ui.fixedNote:ClearAllPoints()
		ui.fixedNote:SetPoint("BOTTOMLEFT", ui.actions, "BOTTOMLEFT", 0, y)
		y = y + ui.fixedNote:GetStringHeight() + 4
	end
	local list = Actions.requestRows(ctx.state, ctx.q, ctx)
	for i = #list, 1, -1 do
		local d, row = list[i], getRequestRow(i)
		local h
		if d.refused then
			row.button:Hide()
			row.button.data = nil
			row.text:Hide()
			row.refusal:SetText(d.note .. (d.reason and (" " .. d.reason) or ""))
			row.refusal:ClearAllPoints()
			row.refusal:SetPoint("BOTTOMLEFT", ui.actions, "BOTTOMLEFT", 0, y)
			row.refusal:Show()
			h = row.refusal:GetStringHeight()
		else
			row.refusal:Hide()
			applyButton(row.button, d)
			local words = {}
			words[#words + 1] = d.reason
			words[#words + 1] = d.note
			row.text:SetText(table.concat(words, "  "))
			row.text:Show()
			h = math.max(ACTION_ROW, row.text:GetStringHeight() + 6)
			-- Bottom-up layout: the button sits at the top of its row's height, the text wraps below it.
			row.button:ClearAllPoints()
			row.button:SetPoint("BOTTOMLEFT", ui.actions, "BOTTOMLEFT", 0, y + h - 22)
			row.button:Show()
		end
		y = y + h + 2
	end
	for i = #list + 1, #requestRows do
		requestRows[i].button:Hide()
		requestRows[i].button.data = nil
		requestRows[i].text:Hide()
		requestRows[i].refusal:Hide()
	end
	ui.requestsTitle:SetShown(#list > 0)
	if #list > 0 then
		ui.requestsTitle:ClearAllPoints()
		ui.requestsTitle:SetPoint("BOTTOMLEFT", ui.actions, "BOTTOMLEFT", 0, y + 2)
		y = y + ui.requestsTitle:GetStringHeight() + 4
	end
	ui.actions:SetHeight(y)
end

-- ---------------------------------------------------------------------------------------------------------
-- Building the frame
-- ---------------------------------------------------------------------------------------------------------
local SETTINGS = {
	{ key = "redact", label = "Redact names in results" },
	{ key = "alwaysAsk", label = "Always ask before running" },
	{ key = "openAtLogin", label = "Open the panel at login when a queue is waiting" },
}

local function build()
	frame = CreateFrame("Frame", nil, UIParent, "BasicFrameTemplateWithInset")
	frame:SetSize(WIDTH, HEIGHT)
	frame:SetFrameStrata("HIGH")
	frame:SetToplevel(true)
	frame:SetClampedToScreen(true)
	frame:SetMovable(true)
	frame:EnableMouse(true)
	frame:RegisterForDrag("LeftButton")
	frame:SetScript("OnDragStart", frame.StartMoving)
	frame:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		ns.guard("panel position", savePosition)
	end)
	frame:SetScript("OnShow", function()
		ns.guard("panel", Panel.refresh)
	end)
	-- The template's close button would call HideUIPanel; hiding our own frame directly keeps Blizzard's panel
	-- manager out of it.
	frame.onCloseCallback = function()
		frame:Hide()
		return false
	end
	frame:Hide()
	restorePosition()

	local inner = WIDTH - 2 * PAD
	ui.header = fontString(frame, "GameFontNormal")
	ui.header:SetPoint("TOP", 0, -5)
	ui.header:SetWordWrap(false)

	ui.status = fontString(frame, "GameFontHighlight", inner)
	ui.lastRun = fontString(frame, "GameFontHighlightSmall", inner)
	ui.problems = fontString(frame, "GameFontRedSmall", inner)
	ui.note = fontString(frame, "GameFontNormalSmall", inner)

	-- Footer, bottom up: settings, then the buttons for the queue.
	ui.checks = {}
	for i, s in ipairs(SETTINGS) do
		local c = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
		c:SetSize(22, 22)
		c:SetPoint("BOTTOMLEFT", PAD - 4, PAD - 6 + (#SETTINGS - i) * 20)
		c.Text:SetText(s.label)
		c.Text:SetFontObject("GameFontHighlightSmall")
		c:SetScript("OnClick", function(self)
			ns.guard("panel setting", ns.setSetting, s.key, self:GetChecked() and true or false)
		end)
		ui.checks[s.key] = c
	end
	ui.copy = button(frame, "Copy diagnostics", 150, function()
		showDiagnostics(ns.diagnosticsText())
	end)
	ui.copy:SetPoint("BOTTOMRIGHT", -PAD, PAD)
	ui.clear = button(frame, "Clear results", 150, function()
		ns.clearResults()
	end)
	ui.clear:SetPoint("BOTTOMRIGHT", ui.copy, "TOPRIGHT", 0, 4)

	local buttonsY = PAD + #SETTINGS * 20 + 8
	ui.run = button(frame, "Run", 220, function()
		ns.approve()
	end)
	ui.run:SetPoint("BOTTOMLEFT", PAD, buttonsY)
	ui.discard = button(frame, "Discard", 120, function()
		ns.discard()
	end)
	ui.discard:SetPoint("LEFT", ui.run, "RIGHT", 8, 0)
	ui.stop = button(frame, "Stop", 120, function()
		ns.stop()
	end)
	ui.stop:SetPoint("BOTTOMLEFT", PAD, buttonsY)
	-- The action area: the assistant's requests on top, the fixed buttons in the bottom row. Every label comes
	-- from Actions.lua; a request contributes only its name, checked args and its reason as quoted text.
	ui.actions = CreateFrame("Frame", nil, frame)
	ui.actions:SetPoint("BOTTOMLEFT", PAD, buttonsY + 28)
	ui.actions:SetSize(inner, ACTION_ROW)
	ui.fixed = {}
	local widths = { 200, 200, 150 }
	for i, w in ipairs(widths) do
		local b = actionButton(ui.actions, w)
		if i == 1 then
			b:SetPoint("BOTTOMLEFT", 0, 0)
		else
			b:SetPoint("LEFT", ui.fixed[i - 1], "RIGHT", 8, 0)
		end
		ui.fixed[i] = b
	end
	ui.fixedNote = fontString(ui.actions, "GameFontNormalSmall", inner)
	ui.requestsTitle = fontString(ui.actions, "GameFontNormalSmall", inner)
	ui.requestsTitle:SetText("The assistant asks for:")

	ui.scroll = CreateFrame("ScrollFrame", nil, frame, "ScrollFrameTemplate")
	ui.content = CreateFrame("Frame", nil, ui.scroll)
	ui.content:SetSize(inner - 18, 1)
	ui.scroll:SetScrollChild(ui.content)
end

-- The top block (status, last run, problems, note) is a stack: an empty line is hidden and the next one moves
-- up into its place. The scroll frame hangs below the last line shown.
local function setOrCollapse(fs, text)
	fs:SetText(text or "")
	fs:SetShown(text ~= nil and text ~= "")
end

local function stackTop()
	local prev
	for _, fs in ipairs({ ui.status, ui.lastRun, ui.problems, ui.note }) do
		if fs:IsShown() then
			fs:ClearAllPoints()
			if prev then
				fs:SetPoint("TOPLEFT", prev, "BOTTOMLEFT", 0, -4)
			else
				fs:SetPoint("TOPLEFT", frame, "TOPLEFT", PAD, -32)
			end
			prev = fs
		end
	end
	ui.scroll:ClearAllPoints()
	ui.scroll:SetPoint(
		"TOPLEFT",
		prev or frame,
		prev and "BOTTOMLEFT" or "TOPLEFT",
		prev and 0 or PAD,
		prev and -8 or -32
	)
	ui.scroll:SetPoint("RIGHT", frame, "RIGHT", -PAD - 18, 0)
	ui.scroll:SetPoint("BOTTOM", ui.actions, "TOP", 0, 6)
end

function Panel.refresh()
	if not frame or not frame:IsShown() then
		return
	end
	local v = ns.view()
	ui.header:SetText(Model.header(v.version, v.queueId, v.fingerprint))
	setOrCollapse(ui.status, Model.statusLine(v.status))
	setOrCollapse(ui.lastRun, Model.lastRunLine(v.lastRun))
	setOrCollapse(ui.problems, table.concat(Model.problems(v.problems), "\n"))
	local note
	if v.state == "awaiting-click" then
		note = "Read the code. Labels can lie, and a loop that never ends freezes the game."
		if v.q and v.q.note then
			note = 'Note from the assistant: "' .. Model.text(v.q.note) .. '"\n' .. note
		end
	end
	setOrCollapse(ui.note, note)
	layoutActions(v.actions)
	stackTop()

	local review = v.state == "awaiting-click"
	local n = v.q and #v.q.probes or 0
	ui.run:SetText(("Run %s %d %s"):format(n == 1 and "this" or "these", n, n == 1 and "probe" or "probes"))
	ui.run:SetShown(review)
	ui.discard:SetShown(review)
	ui.stop:SetShown(v.state == "running")
	ui.clear:SetEnabled(v.state ~= "running" and v.runCount > 0)
	for key, c in pairs(ui.checks) do
		c:SetChecked(ns.db.settings[key] and true or false)
	end

	if v.rowsKey ~= Panel.rowsKey then
		expanded = {}
		Panel.rowsKey = v.rowsKey
	end
	layoutRows(Model.rows(v.state, v.q, v.run))
end

function Panel.show()
	if not frame then
		build()
	end
	frame:Show()
end

function Panel.toggle()
	if frame and frame:IsShown() then
		frame:Hide()
	else
		Panel.show()
	end
end

function Panel.isShown()
	return frame ~= nil and frame:IsShown()
end
