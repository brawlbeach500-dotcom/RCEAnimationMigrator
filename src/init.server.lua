--!strict
-- RCE Animation Migrator
-- ------------------------------------------------------------------
-- Recursively publishes KeyframeSequences from:
--     ReplicatedFirst["Animations To Reupload"]
-- and rewires matching Animation.AnimationId values under:
--     ReplicatedStorage.RCE_Engine.Animations
--
-- Simple flow:
--   1. Requirements are checked automatically (API, ownership, source).
--   2. Animations are scanned automatically once the source exists.
--   3. User picks User or Group as destination.
--   4. "Start Migration" -> confirm -> migration runs immediately with
--      live progress, retries, and visible errors.
--
-- The plugin also checks GitHub for the latest release. When this build is
-- older than the latest release, the panel says so and Start Migration is
-- blocked until the local plugin is replaced with the new build.
--
-- Publishes up to MAX_PARALLEL animations at a time for maximum speed.
-- Temporary errors (rate limits, network) retry inside the run with
-- backoff, so rate limits only add delay, they do not fail items. An item
-- fails only after MAX_ATTEMPTS tries or on a permanent error.
--
-- First-party dev tool: only touches instances inside YOUR OWN open place.
-- Publishes with AssetService:CreatePlatformContentAsync. See README.md.
-- ------------------------------------------------------------------

local ReplicatedFirst = game:GetService("ReplicatedFirst")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local AssetService = game:GetService("AssetService")
local HttpService = game:GetService("HttpService")

local SOURCE_PATH = { "Animations To Reupload" } -- relative to ReplicatedFirst
local DEST_PATH = { "RCE_Engine", "Animations" } -- relative to ReplicatedStorage

local MAX_PARALLEL = 16 -- animations upload at the same time (higher = faster, more rate-limit retries)
local PUBLISH_INTERVAL = 0.05 -- seconds between uploads on the same worker
local MAX_ATTEMPTS = 8 -- attempts per animation before it is reported as failed
local RETRY_BASE_DELAY = 2 -- seconds; backoff starts here (2s, 4s, 8s, 16s, 30s)
local RETRY_MAX_DELAY = 30 -- seconds; backoff never waits longer than this

-- Version check. PLUGIN_VERSION must match the release tag on GitHub (v1.0.4).
local PLUGIN_VERSION = "1.0.4"
local UPDATE_REPO = "brawlbeach500-dotcom/RCEAnimationMigrator"
local UPDATE_API_URL = "https://api.github.com/repos/" .. UPDATE_REPO .. "/releases/latest"
local UPDATE_PAGE_URL = "https://github.com/" .. UPDATE_REPO .. "/releases/latest"
local UPDATE_CHECK_COOLDOWN = 600 -- seconds; minimum wait between automatic GitHub checks

----------------------------------------------------------------------
-- Settings persistence
----------------------------------------------------------------------

local function getSetting(key: string, default: any): any
	local ok, value = pcall(function()
		return plugin:GetSetting(key)
	end)
	if ok and value ~= nil then
		return value
	end
	return default
end

local function setSetting(key: string, value: any)
	pcall(function()
		plugin:SetSetting(key, value)
	end)
end

----------------------------------------------------------------------
-- Game ownership
----------------------------------------------------------------------

-- If this place belongs to a Group, uploads must go to that Group. The
-- personal account path is rejected for group-owned places. Detected once
-- up front so the UI can check it automatically.
local function getGameOwnerInfo(): (string, number?)
	local ok, creatorType, creatorId = pcall(function()
		return game.CreatorType, game.CreatorId
	end)
	if not ok then
		return "Unknown", nil
	end
	if creatorType == Enum.CreatorType.Group then
		return "Group", creatorId
	end
	return "User", creatorId
end

local GAME_OWNER_TYPE, GAME_OWNER_ID = getGameOwnerInfo()

----------------------------------------------------------------------
-- Theme (follows Studio's own colors)
----------------------------------------------------------------------

local StudioSettings = settings():GetService("Studio")

local function studioColor(name: string): Color3?
	local ok, col = pcall(function()
		return StudioSettings.Theme:GetColor(Enum.StudioStyleGuideColor[name])
	end)
	if ok then
		return col :: Color3
	end
	return nil
end

local FALLBACK = {
	BG = Color3.fromRGB(44, 44, 44),
	PANEL = Color3.fromRGB(55, 55, 55),
	PANEL_ALT = Color3.fromRGB(50, 50, 50),
	BORDER = Color3.fromRGB(70, 70, 70),
	TEXT = Color3.fromRGB(232, 232, 232),
	SUBTEXT = Color3.fromRGB(160, 160, 160),
	ACCENT = Color3.fromRGB(0, 162, 255),
	ACCENT_DIM = Color3.fromRGB(0, 110, 175),
	SUCCESS = Color3.fromRGB(90, 200, 110),
	ERROR = Color3.fromRGB(235, 90, 90),
	ERROR_DIM = Color3.fromRGB(120, 60, 60),
	WARN = Color3.fromRGB(235, 180, 70),
	WARN_DIM = Color3.fromRGB(95, 75, 32),
	ON_ACCENT = Color3.new(1, 1, 1),
}

local function buildPalette(): { [string]: Color3 }
	local bg = studioColor("MainBackground") or FALLBACK.BG
	local brightness = bg.R * 0.299 + bg.G * 0.587 + bg.B * 0.114
	local light = brightness > 0.55
	return {
		BG = bg,
		PANEL = studioColor("Tab") or FALLBACK.PANEL,
		PANEL_ALT = studioColor("TableItem") or studioColor("Tab") or FALLBACK.PANEL_ALT,
		BORDER = studioColor("Border") or FALLBACK.BORDER,
		TEXT = studioColor("MainText") or FALLBACK.TEXT,
		SUBTEXT = studioColor("SubText") or studioColor("DimmedText") or FALLBACK.SUBTEXT,
		ACCENT = if light then Color3.fromRGB(0, 110, 200) else FALLBACK.ACCENT,
		ACCENT_DIM = if light then Color3.fromRGB(140, 180, 215) else FALLBACK.ACCENT_DIM,
		SUCCESS = if light then Color3.fromRGB(25, 140, 65) else FALLBACK.SUCCESS,
		ERROR = if light then Color3.fromRGB(195, 45, 45) else FALLBACK.ERROR,
		ERROR_DIM = FALLBACK.ERROR_DIM,
		WARN = if light then Color3.fromRGB(175, 115, 10) else FALLBACK.WARN,
		WARN_DIM = FALLBACK.WARN_DIM,
		ON_ACCENT = Color3.new(1, 1, 1),
	}
end

local PALETTE = buildPalette()

----------------------------------------------------------------------
-- Toolbar / dock widget setup
----------------------------------------------------------------------

local toolbar = plugin:CreateToolbar("RCE Animation Migrator")
local toggleButton = toolbar:CreateButton(
	"Animation Migrator",
	"Open the RCE Animation Migrator panel",
	"rbxassetid://4458901886" -- placeholder icon
)
toggleButton.ClickableWhenViewportHidden = true

local widgetInfo = DockWidgetPluginGuiInfo.new(
	Enum.InitialDockState.Float,
	false,
	false,
	620, -- default width
	760, -- default height
	480, -- min width
	520 -- min height
)

local widget = plugin:CreateDockWidgetPluginGui("RCEAnimationMigratorWidget", widgetInfo)
widget.Title = "RCE Animation Migrator"

toggleButton.Click:Connect(function()
	widget.Enabled = not widget.Enabled
end)

widget:GetPropertyChangedSignal("Enabled"):Connect(function()
	toggleButton:SetActive(widget.Enabled)
end)

----------------------------------------------------------------------
-- UI helpers
----------------------------------------------------------------------

type LabelOpts = {
	Bold: boolean?,
	TextSize: number?,
	Align: Enum.TextXAlignment?,
	Wrapped: boolean?,
	ColorKey: string?,
}

local function corner(parent: Instance, radius: number): UICorner
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, radius)
	c.Parent = parent
	return c
end

local function addStroke(parent: Instance, colorKey: string, thickness: number?): UIStroke
	local s = Instance.new("UIStroke")
	s.Color = PALETTE[colorKey]
	s.Thickness = thickness or 1
	s.Parent = parent
	return s
end

local function makeLabel(parent: Instance, text: string, size: UDim2, opts: LabelOpts?): TextLabel
	local o: LabelOpts = opts or {}
	local label = Instance.new("TextLabel")
	label.Text = text
	label.Size = size
	label.BackgroundTransparency = 1
	label.Font = if o.Bold then Enum.Font.GothamBold else Enum.Font.Gotham
	label.TextSize = o.TextSize or 14
	label.TextXAlignment = o.Align or Enum.TextXAlignment.Left
	label.TextYAlignment = Enum.TextYAlignment.Center
	label.TextWrapped = o.Wrapped or false
	label.TextColor3 = PALETTE[o.ColorKey or "TEXT"]
	label.Parent = parent
	return label
end

-- Buttons are always clickable (Active stays true). Enabled/disabled state
-- is visual only; click handlers explain why an action cannot run yet.
local function makeButton(parent: Instance, text: string, size: UDim2, bgKey: string, textKey: string?): TextButton
	local btn = Instance.new("TextButton")
	btn.Text = text
	btn.Size = size
	btn.Font = Enum.Font.GothamBold
	btn.TextSize = 13
	btn.Active = true
	btn.AutoButtonColor = false
	btn.BackgroundColor3 = PALETTE[bgKey]
	btn.TextColor3 = PALETTE[textKey or "ON_ACCENT"]
	btn.Parent = parent
	corner(btn, 6)
	return btn
end

local function makeTextBox(parent: Instance, placeholder: string, defaultText: string): TextBox
	local box = Instance.new("TextBox")
	box.Size = UDim2.new(1, 0, 0, 26)
	box.PlaceholderText = placeholder
	box.Text = defaultText
	box.ClearTextOnFocus = false
	box.Font = Enum.Font.Gotham
	box.TextSize = 13
	box.TextXAlignment = Enum.TextXAlignment.Left
	box.BackgroundColor3 = PALETTE.BG
	box.TextColor3 = PALETTE.TEXT
	box.PlaceholderColor3 = PALETTE.SUBTEXT
	box.Parent = parent
	corner(box, 4)
	addStroke(box, "BORDER")
	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 8)
	pad.PaddingRight = UDim.new(0, 8)
	pad.Parent = box
	return box
end

local function makePanel(parent: Instance, order: number): Frame
	local panel = Instance.new("Frame")
	panel.Size = UDim2.new(1, 0, 0, 0)
	panel.AutomaticSize = Enum.AutomaticSize.Y
	panel.LayoutOrder = order
	panel.BackgroundColor3 = PALETTE.PANEL
	panel.Parent = parent
	corner(panel, 8)
	addStroke(panel, "BORDER")

	local pad = Instance.new("UIPadding")
	pad.PaddingTop = UDim.new(0, 12)
	pad.PaddingBottom = UDim.new(0, 12)
	pad.PaddingLeft = UDim.new(0, 14)
	pad.PaddingRight = UDim.new(0, 14)
	pad.Parent = panel

	local layout = Instance.new("UIListLayout")
	layout.SortOrder = Enum.SortOrder.LayoutOrder
	layout.Padding = UDim.new(0, 8)
	layout.Parent = panel

	return panel
end

type CheckRow = {
	row: Frame,
	icon: TextLabel,
	title: TextLabel,
	detail: TextLabel,
	action: TextButton,
}

local function makeCheckRow(parent: Instance, order: number, titleText: string): CheckRow
	local row = Instance.new("Frame")
	row.Size = UDim2.new(1, 0, 0, 0)
	row.AutomaticSize = Enum.AutomaticSize.Y
	row.BackgroundTransparency = 1
	row.LayoutOrder = order
	row.Parent = parent

	local rowLayout = Instance.new("UIListLayout")
	rowLayout.FillDirection = Enum.FillDirection.Horizontal
	rowLayout.VerticalAlignment = Enum.VerticalAlignment.Top
	rowLayout.Padding = UDim.new(0, 8)
	rowLayout.Parent = row

	local icon = makeLabel(row, "\226\128\162", UDim2.new(0, 18, 0, 18), {
		Bold = true,
		TextSize = 14,
		ColorKey = "SUBTEXT",
	})
	icon.LayoutOrder = 1

	local textCol = Instance.new("Frame")
	textCol.Size = UDim2.new(1, -26, 0, 0)
	textCol.AutomaticSize = Enum.AutomaticSize.Y
	textCol.BackgroundTransparency = 1
	textCol.LayoutOrder = 2
	textCol.Parent = row

	local colLayout = Instance.new("UIListLayout")
	colLayout.SortOrder = Enum.SortOrder.LayoutOrder
	colLayout.Padding = UDim.new(0, 2)
	colLayout.Parent = textCol

	local title = makeLabel(textCol, titleText, UDim2.new(1, 0, 0, 16), { TextSize = 13, Bold = true })
	title.AutomaticSize = Enum.AutomaticSize.Y
	title.TextWrapped = true
	title.LayoutOrder = 1

	local detail = makeLabel(textCol, "", UDim2.new(1, 0, 0, 14), {
		TextSize = 12,
		Wrapped = true,
		ColorKey = "SUBTEXT",
	})
	detail.AutomaticSize = Enum.AutomaticSize.Y
	detail.LayoutOrder = 2

	local action = makeButton(textCol, "", UDim2.new(0, 140, 0, 24), "PANEL_ALT", "TEXT")
	action.TextSize = 12
	action.Visible = false
	action.LayoutOrder = 3
	addStroke(action, "BORDER")

	return { row = row, icon = icon, title = title, detail = detail, action = action }
end

local function setCheckRow(h: CheckRow, state: string, detailText: string)
	if state == "ok" then
		h.icon.Text = "\226\156\147"
		h.icon.TextColor3 = PALETTE.SUCCESS
	elseif state == "warn" then
		h.icon.Text = "!"
		h.icon.TextColor3 = PALETTE.WARN
	elseif state == "fail" then
		h.icon.Text = "\226\156\149"
		h.icon.TextColor3 = PALETTE.ERROR
	else
		h.icon.Text = "\226\128\162"
		h.icon.TextColor3 = PALETTE.SUBTEXT
	end
	h.detail.Text = detailText
end

-- Wraps a click handler so an internal error can never be swallowed.
local appendLogLine: (string, string?, { string }?) -> Instance

local function onClick(btn: GuiButton, fn: () -> ())
	btn.MouseButton1Click:Connect(function()
		local ok, err = pcall(fn)
		if not ok then
			local msg = "Internal error: " .. tostring(err)
			print("[RCE Migrator] " .. msg)
			appendLogLine(msg, "ERROR")
		end
	end)
end

-- Makes the last visible child in a vertical list fill the remaining height.
local function resizeFillChild(
	container: GuiObject,
	containerLayout: UIListLayout,
	containerPadding: UIPadding,
	fillChild: GuiObject,
	minHeight: number
)
	local total = container.AbsoluteSize.Y - containerPadding.PaddingTop.Offset - containerPadding.PaddingBottom.Offset
	local othersHeight = 0
	local visibleCount = 0
	for _, child in ipairs(container:GetChildren()) do
		if child:IsA("GuiObject") and child.Visible then
			visibleCount += 1
			if child ~= fillChild then
				othersHeight += child.AbsoluteSize.Y
			end
		end
	end
	local gaps = math.max(0, visibleCount - 1) * containerLayout.Padding.Offset
	local h = total - othersHeight - gaps
	fillChild.Size = UDim2.new(1, 0, 0, math.max(h, minHeight))
end

type ScanEntry = { path: { string }, kf: KeyframeSequence }

----------------------------------------------------------------------
-- Destination state (initialized before UI build)
----------------------------------------------------------------------

local savedIsGroup = getSetting("RCEAnimationMigrator_UploadIsGroup", nil)
local destinationIsGroup: boolean = if savedIsGroup == nil
	then (GAME_OWNER_TYPE == "Group")
	else (savedIsGroup == true)

local savedGroupId = getSetting("RCEAnimationMigrator_GroupId", "") :: string
if (savedGroupId == nil or savedGroupId == "") and GAME_OWNER_TYPE == "Group" and GAME_OWNER_ID then
	savedGroupId = tostring(GAME_OWNER_ID)
end

----------------------------------------------------------------------
-- Root layout
----------------------------------------------------------------------

local root = Instance.new("Frame")
root.Size = UDim2.fromScale(1, 1)
root.BorderSizePixel = 0
root.BackgroundColor3 = PALETTE.BG
root.Parent = widget

local rootPadding = Instance.new("UIPadding")
rootPadding.PaddingTop = UDim.new(0, 16)
rootPadding.PaddingBottom = UDim.new(0, 16)
rootPadding.PaddingLeft = UDim.new(0, 18)
rootPadding.PaddingRight = UDim.new(0, 18)
rootPadding.Parent = root

local rootLayout = Instance.new("UIListLayout")
rootLayout.FillDirection = Enum.FillDirection.Vertical
rootLayout.SortOrder = Enum.SortOrder.LayoutOrder
rootLayout.Padding = UDim.new(0, 10)
rootLayout.Parent = root

-- Header ----------------------------------------------------------------

local header = Instance.new("Frame")
header.Size = UDim2.new(1, 0, 0, 42)
header.BackgroundTransparency = 1
header.LayoutOrder = 1
header.Parent = root

makeLabel(header, "RCE Animation Migrator", UDim2.new(1, 0, 0, 24), { Bold = true, TextSize = 19 })
local pathsLabel = makeLabel(
	header,
	("ReplicatedFirst/%s  ->  ReplicatedStorage/%s"):format(
		table.concat(SOURCE_PATH, "/"),
		table.concat(DEST_PATH, "/")
	),
	UDim2.new(1, 0, 0, 16),
	{ TextSize = 11, ColorKey = "SUBTEXT" }
)
pathsLabel.Position = UDim2.new(0, 0, 0, 24)

-- Body (fills remaining height; holds the two views) ---------------------

local body = Instance.new("Frame")
body.Size = UDim2.new(1, 0, 1, -84) -- 42 header + 10 gap + 32 root padding
body.BackgroundTransparency = 1
body.LayoutOrder = 2
body.Parent = root

----------------------------------------------------------------------
-- Main view: checks, destination, start
----------------------------------------------------------------------

local mainView = Instance.new("ScrollingFrame")
mainView.Size = UDim2.fromScale(1, 1)
mainView.BackgroundTransparency = 1
mainView.BorderSizePixel = 0
mainView.ScrollBarThickness = 6
mainView.CanvasSize = UDim2.new(0, 0, 0, 0)
mainView.AutomaticCanvasSize = Enum.AutomaticSize.Y
mainView.Parent = body

local mainLayout = Instance.new("UIListLayout")
mainLayout.SortOrder = Enum.SortOrder.LayoutOrder
mainLayout.Padding = UDim.new(0, 10)
mainLayout.Parent = mainView

-- Summary banner
local summaryBanner = Instance.new("Frame")
summaryBanner.Size = UDim2.new(1, 0, 0, 0)
summaryBanner.AutomaticSize = Enum.AutomaticSize.Y
summaryBanner.LayoutOrder = 1
summaryBanner.BackgroundColor3 = PALETTE.PANEL
summaryBanner.Parent = mainView
corner(summaryBanner, 8)
local summaryStroke = addStroke(summaryBanner, "BORDER")

local summaryPad = Instance.new("UIPadding")
summaryPad.PaddingTop = UDim.new(0, 12)
summaryPad.PaddingBottom = UDim.new(0, 12)
summaryPad.PaddingLeft = UDim.new(0, 14)
summaryPad.PaddingRight = UDim.new(0, 14)
summaryPad.Parent = summaryBanner

local summaryLabel = makeLabel(summaryBanner, "Checking your place...", UDim2.new(1, 0, 0, 0), {
	Bold = true,
	TextSize = 15,
	Wrapped = true,
})
summaryLabel.AutomaticSize = Enum.AutomaticSize.Y

-- Destination panel
local destPanel = makePanel(mainView, 2)

local destTitle = makeLabel(destPanel, "Where should the animations go?", UDim2.new(1, 0, 0, 18), {
	Bold = true,
	TextSize = 14,
})
destTitle.LayoutOrder = 1

local destHolder = Instance.new("Frame")
destHolder.Size = UDim2.new(1, 0, 0, 30)
destHolder.LayoutOrder = 2
destHolder.BackgroundColor3 = PALETTE.BG
destHolder.Parent = destPanel
corner(destHolder, 6)
addStroke(destHolder, "BORDER")

local destHolderLayout = Instance.new("UIListLayout")
destHolderLayout.FillDirection = Enum.FillDirection.Horizontal
destHolderLayout.Parent = destHolder

local userBtn = makeButton(destHolder, "User (my account)", UDim2.new(0.5, 0, 1, 0), "BG", "SUBTEXT")
userBtn.TextSize = 12
local groupBtn = makeButton(destHolder, "Group", UDim2.new(0.5, 0, 1, 0), "BG", "SUBTEXT")
groupBtn.TextSize = 12

local groupRow = Instance.new("Frame")
groupRow.Size = UDim2.new(1, 0, 0, 44)
groupRow.LayoutOrder = 3
groupRow.BackgroundTransparency = 1
groupRow.Visible = destinationIsGroup
groupRow.Parent = destPanel

local groupIdLabel = makeLabel(groupRow, "Group ID:", UDim2.new(1, 0, 0, 16), { TextSize = 12, ColorKey = "SUBTEXT" })
groupIdLabel.Position = UDim2.new(0, 0, 0, 0)
local groupIdBox = makeTextBox(groupRow, "e.g. 1234567", savedGroupId)
groupIdBox.Position = UDim2.new(0, 0, 0, 18)

local destinationHintLabel = makeLabel(destPanel, "", UDim2.new(1, 0, 0, 14), {
	TextSize = 12,
	ColorKey = "SUBTEXT",
	Wrapped = true,
})
destinationHintLabel.AutomaticSize = Enum.AutomaticSize.Y
destinationHintLabel.LayoutOrder = 4

-- Checks panel
local checksPanel = makePanel(mainView, 3)

local checksHeader = Instance.new("Frame")
checksHeader.Size = UDim2.new(1, 0, 0, 24)
checksHeader.BackgroundTransparency = 1
checksHeader.LayoutOrder = 1
checksHeader.Parent = checksPanel

makeLabel(checksHeader, "Automatic checks", UDim2.new(1, -90, 1, 0), { Bold = true, TextSize = 14 })
local recheckButton = makeButton(checksHeader, "Re-check", UDim2.new(0, 82, 1, 0), "PANEL_ALT", "TEXT")
recheckButton.Position = UDim2.new(1, -82, 0, 0)
recheckButton.TextSize = 11
addStroke(recheckButton, "BORDER")

local apiRow = makeCheckRow(checksPanel, 2, "Publish API: AssetService:CreatePlatformContentAsync")

local updateRow = makeCheckRow(checksPanel, 3, ("Plugin version: latest GitHub release (this build is v%s)"):format(PLUGIN_VERSION))
local destRow = makeCheckRow(checksPanel, 4, "Destination and place ownership")
local sourceRow = makeCheckRow(checksPanel, 5, ("Source folder: ReplicatedFirst/%s"):format(table.concat(SOURCE_PATH, "/")))
local scanRow = makeCheckRow(checksPanel, 6, "Animations to migrate")

-- Start button
local startButton = makeButton(mainView, "Start Migration", UDim2.new(1, 0, 0, 44), "ACCENT_DIM")
startButton.LayoutOrder = 4
startButton.TextSize = 16

local startNote = makeLabel(
	mainView,
	"Checks and scan run automatically. You confirm before anything is published.",
	UDim2.new(1, 0, 0, 14),
	{ TextSize = 11, ColorKey = "SUBTEXT", Wrapped = true }
)
startNote.AutomaticSize = Enum.AutomaticSize.Y
startNote.LayoutOrder = 5

----------------------------------------------------------------------
-- Run view: progress, status, log
----------------------------------------------------------------------

local runView = Instance.new("Frame")
runView.Size = UDim2.fromScale(1, 1)
runView.BackgroundTransparency = 1
runView.Visible = false
runView.Parent = body

local runPadding = Instance.new("UIPadding")
runPadding.Parent = runView

local runLayout = Instance.new("UIListLayout")
runLayout.SortOrder = Enum.SortOrder.LayoutOrder
runLayout.Padding = UDim.new(0, 10)
runLayout.Parent = runView

-- Top half: summary card (status, progress, counters, buttons)
local runSummary = Instance.new("Frame")
runSummary.Size = UDim2.new(1, 0, 0, 200)
runSummary.BackgroundColor3 = PALETTE.PANEL
runSummary.LayoutOrder = 1
runSummary.Parent = runView
corner(runSummary, 8)
addStroke(runSummary, "BORDER")

local runSummaryPad = Instance.new("UIPadding")
runSummaryPad.PaddingTop = UDim.new(0, 12)
runSummaryPad.PaddingBottom = UDim.new(0, 12)
runSummaryPad.PaddingLeft = UDim.new(0, 14)
runSummaryPad.PaddingRight = UDim.new(0, 14)
runSummaryPad.Parent = runSummary

local runSummaryLayout = Instance.new("UIListLayout")
runSummaryLayout.SortOrder = Enum.SortOrder.LayoutOrder
runSummaryLayout.Padding = UDim.new(0, 8)
runSummaryLayout.Parent = runSummary

local runStatusLabel = makeLabel(runSummary, "Starting migration...", UDim2.new(1, 0, 0, 0), {
	Bold = true,
	TextSize = 16,
	Wrapped = true,
})
runStatusLabel.AutomaticSize = Enum.AutomaticSize.Y
runStatusLabel.LayoutOrder = 1

local progressTrack = Instance.new("Frame")
progressTrack.Size = UDim2.new(1, 0, 0, 10)
progressTrack.LayoutOrder = 2
progressTrack.BackgroundColor3 = PALETTE.BG
progressTrack.Parent = runSummary
corner(progressTrack, 5)

local progressFill = Instance.new("Frame")
progressFill.Size = UDim2.new(0, 0, 1, 0)
progressFill.BorderSizePixel = 0
progressFill.BackgroundColor3 = PALETTE.ACCENT
progressFill.Parent = progressTrack
corner(progressFill, 5)

local function setProgress(fraction: number)
	fraction = math.clamp(fraction, 0, 1)
	progressFill.Size = UDim2.new(fraction, 0, 1, 0)
end

local statsRow = Instance.new("Frame")
statsRow.Size = UDim2.new(1, 0, 0, 52)
statsRow.BackgroundTransparency = 1
statsRow.LayoutOrder = 3
statsRow.Parent = runSummary

local statsRowLayout = Instance.new("UIListLayout")
statsRowLayout.FillDirection = Enum.FillDirection.Horizontal
statsRowLayout.Padding = UDim.new(0, 8)
statsRowLayout.Parent = statsRow

local function makeStatTile(caption: string, colorKey: string, order: number): TextLabel
	local tile = Instance.new("Frame")
	tile.Size = UDim2.new(0.25, -6, 1, 0)
	tile.BackgroundColor3 = PALETTE.BG
	tile.LayoutOrder = order
	tile.Parent = statsRow
	corner(tile, 6)
	addStroke(tile, "BORDER")

	local value = makeLabel(tile, "0", UDim2.new(1, 0, 1, -14), { Bold = true, TextSize = 20 })
	value.TextColor3 = PALETTE[colorKey]
	value.TextXAlignment = Enum.TextXAlignment.Center
	local cap = makeLabel(tile, caption, UDim2.new(1, 0, 0, 12), { TextSize = 10, ColorKey = "SUBTEXT" })
	cap.TextXAlignment = Enum.TextXAlignment.Center
	cap.Position = UDim2.new(0, 0, 1, -14)
	return value
end

local successValue = makeStatTile("Success", "SUCCESS", 1)
local failedValue = makeStatTile("Failed", "ERROR", 2)
local remainingValue = makeStatTile("Remaining", "TEXT", 3)
local retriesValue = makeStatTile("Retries", "WARN", 4)

local elapsedLabel = makeLabel(runSummary, "Elapsed: 0:00", UDim2.new(1, 0, 0, 16), {
	TextSize = 12,
	ColorKey = "SUBTEXT",
})
elapsedLabel.LayoutOrder = 4

local runButtonsRow = Instance.new("Frame")
runButtonsRow.Size = UDim2.new(1, 0, 0, 32)
runButtonsRow.BackgroundTransparency = 1
runButtonsRow.LayoutOrder = 5
runButtonsRow.Parent = runSummary

local runButtonsLayout = Instance.new("UIListLayout")
runButtonsLayout.FillDirection = Enum.FillDirection.Horizontal
runButtonsLayout.Padding = UDim.new(0, 8)
runButtonsLayout.Parent = runButtonsRow

local cancelButton = makeButton(runButtonsRow, "Cancel", UDim2.new(0, 90, 1, 0), "ERROR_DIM")
cancelButton.Visible = false
local retryButton = makeButton(runButtonsRow, "Retry now", UDim2.new(0, 150, 1, 0), "WARN", "TEXT")
retryButton.Visible = false
local backButton = makeButton(runButtonsRow, "Back to overview", UDim2.new(0, 160, 1, 0), "PANEL_ALT", "TEXT")
backButton.Visible = false
addStroke(backButton, "BORDER")
local terminalToggleButton = makeButton(runButtonsRow, "Show terminal", UDim2.new(0, 130, 1, 0), "PANEL_ALT", "TEXT")
addStroke(terminalToggleButton, "BORDER")

-- Bottom half: terminal with the logs, hidden until the button is clicked
local terminalPanel = Instance.new("Frame")
terminalPanel.Size = UDim2.new(1, 0, 0, 160)
terminalPanel.LayoutOrder = 2
terminalPanel.Visible = false
terminalPanel.BackgroundColor3 = PALETTE.BG
terminalPanel.Parent = runView
corner(terminalPanel, 8)
addStroke(terminalPanel, "BORDER")

local terminalPad = Instance.new("UIPadding")
terminalPad.PaddingTop = UDim.new(0, 8)
terminalPad.PaddingBottom = UDim.new(0, 8)
terminalPad.PaddingLeft = UDim.new(0, 10)
terminalPad.PaddingRight = UDim.new(0, 10)
terminalPad.Parent = terminalPanel

local terminalTitle = makeLabel(terminalPanel, "Terminal - migration log", UDim2.new(1, 0, 0, 14), {
	TextSize = 11,
	ColorKey = "SUBTEXT",
})
terminalTitle.Font = Enum.Font.Code
terminalTitle.Position = UDim2.new(0, 0, 0, 0)

local logFrame = Instance.new("ScrollingFrame")
logFrame.Size = UDim2.new(1, 0, 1, -18)
logFrame.Position = UDim2.new(0, 0, 0, 18)
logFrame.BorderSizePixel = 0
logFrame.ScrollBarThickness = 6
logFrame.CanvasSize = UDim2.new(0, 0, 0, 0)
logFrame.AutomaticCanvasSize = Enum.AutomaticSize.Y
logFrame.BackgroundTransparency = 1
logFrame.Parent = terminalPanel

local logLayout = Instance.new("UIListLayout")
logLayout.SortOrder = Enum.SortOrder.LayoutOrder
logLayout.Padding = UDim.new(0, 2)
logLayout.Parent = logFrame

local function resizeRunLog()
	if terminalPanel.Visible then
		resizeFillChild(runView, runLayout, runPadding, terminalPanel, 120)
	else
		resizeFillChild(runView, runLayout, runPadding, runSummary, 220)
	end
end

runView:GetPropertyChangedSignal("AbsoluteSize"):Connect(resizeRunLog)

local function setTerminalVisible(visible: boolean)
	terminalPanel.Visible = visible
	terminalToggleButton.Text = if visible then "Hide terminal" else "Show terminal"
	task.defer(resizeRunLog)
	if visible then
		task.defer(function()
			logFrame.CanvasPosition = Vector2.new(0, math.max(0, logFrame.AbsoluteCanvasSize.Y))
		end)
	end
end

local function showRunView()
	mainView.Visible = false
	runView.Visible = true
	task.defer(resizeRunLog)
end

local function showMainView()
	runView.Visible = false
	mainView.Visible = true
	mainView.CanvasPosition = Vector2.new(0, 0)
end

----------------------------------------------------------------------
-- Confirmation overlay
----------------------------------------------------------------------

local confirmOverlay = Instance.new("Frame")
confirmOverlay.Size = UDim2.fromScale(1, 1)
confirmOverlay.BackgroundColor3 = PALETTE.BG
confirmOverlay.BorderSizePixel = 0
confirmOverlay.Visible = false
confirmOverlay.ZIndex = 50
confirmOverlay.Parent = widget

local confirmPanel = Instance.new("Frame")
confirmPanel.AnchorPoint = Vector2.new(0.5, 0.5)
confirmPanel.Position = UDim2.fromScale(0.5, 0.5)
confirmPanel.Size = UDim2.new(1, -48, 0, 0)
confirmPanel.AutomaticSize = Enum.AutomaticSize.Y
confirmPanel.BackgroundColor3 = PALETTE.PANEL
confirmPanel.ZIndex = 51
confirmPanel.Parent = confirmOverlay
corner(confirmPanel, 10)
addStroke(confirmPanel, "BORDER")

local confirmPad = Instance.new("UIPadding")
confirmPad.PaddingTop = UDim.new(0, 18)
confirmPad.PaddingBottom = UDim.new(0, 18)
confirmPad.PaddingLeft = UDim.new(0, 18)
confirmPad.PaddingRight = UDim.new(0, 18)
confirmPad.Parent = confirmPanel

local confirmLayout = Instance.new("UIListLayout")
confirmLayout.SortOrder = Enum.SortOrder.LayoutOrder
confirmLayout.Padding = UDim.new(0, 12)
confirmLayout.Parent = confirmPanel

local confirmTitle = makeLabel(confirmPanel, "Start migration?", UDim2.new(1, 0, 0, 26), {
	Bold = true,
	TextSize = 18,
})
confirmTitle.LayoutOrder = 1

local confirmBody = makeLabel(confirmPanel, "", UDim2.new(1, 0, 0, 0), {
	TextSize = 13,
	Wrapped = true,
})
confirmBody.AutomaticSize = Enum.AutomaticSize.Y
confirmBody.TextYAlignment = Enum.TextYAlignment.Top
confirmBody.LayoutOrder = 2

local confirmButtonRow = Instance.new("Frame")
confirmButtonRow.Size = UDim2.new(1, 0, 0, 34)
confirmButtonRow.BackgroundTransparency = 1
confirmButtonRow.LayoutOrder = 3
confirmButtonRow.Parent = confirmPanel

local confirmButtonLayout = Instance.new("UIListLayout")
confirmButtonLayout.FillDirection = Enum.FillDirection.Horizontal
confirmButtonLayout.Padding = UDim.new(0, 10)
confirmButtonLayout.Parent = confirmButtonRow

local confirmCancelButton = makeButton(confirmButtonRow, "Cancel", UDim2.new(0.4, -5, 1, 0), "PANEL_ALT", "TEXT")
addStroke(confirmCancelButton, "BORDER")
local confirmStartButton = makeButton(
	confirmButtonRow,
	"Yes, start migration",
	UDim2.new(0.6, -5, 1, 0),
	"ACCENT"
)

-- Children must have a higher ZIndex than the overlay, or the overlay
-- fill covers them and the dialog looks empty.
confirmTitle.ZIndex = 51
confirmBody.ZIndex = 51
confirmButtonRow.ZIndex = 51
confirmCancelButton.ZIndex = 51
confirmStartButton.ZIndex = 51

----------------------------------------------------------------------
-- State
----------------------------------------------------------------------

local scanEntries: { ScanEntry } = {}
local scanDone = false
local sourceDirty = true
local unfinishedEntries: { ScanEntry } = {}

local isRunning = false
local cancelRequested = false

-- Upload permission check state: "on", "off", "unknown", or nil before
-- the first probe. Studio gives no API to read the "Allow Local Plugins To
-- Create Assets" setting, so the plugin probes the publish API instead.
local permissionState: string? = nil
local apiOk = false

-- Update check state: "ok" (on the latest release), "outdated" (GitHub has
-- a newer release), "unknown" (GitHub could not be read), or nil before
-- the first check.
local updateState: string? = nil
local updateDetail = ""
local latestVersion: string? = nil
local lastUpdateCheck = 0

----------------------------------------------------------------------
-- Path and asset helpers
----------------------------------------------------------------------

local function resolvePath(rootInst: Instance, pathParts: { string }): Instance?
	local current = rootInst
	for _, part in ipairs(pathParts) do
		local child = current:FindFirstChild(part)
		if not child then
			return nil
		end
		current = child
	end
	return current
end

local function ensureFolderPath(rootInst: Instance, pathParts: { string }): Instance
	local current = rootInst
	for _, part in ipairs(pathParts) do
		local child = current:FindFirstChild(part)
		if not child then
			local folder = Instance.new("Folder")
			folder.Name = part
			folder.Parent = current
			child = folder
		end
		current = child
	end
	return current
end

local function findAllKeyframeSequences(container: Instance, currentPath: { string }, results: { ScanEntry })
	for _, child in ipairs(container:GetChildren()) do
		local newPath = table.clone(currentPath)
		table.insert(newPath, child.Name)

		if child:IsA("KeyframeSequence") then
			table.insert(results, { path = newPath, kf = child :: KeyframeSequence })
		else
			findAllKeyframeSequences(child, newPath, results)
		end
	end
end

local function isApiAvailable(): boolean
	return typeof((AssetService :: any).CreatePlatformContentAsync) == "function"
end

-- True when an upload error means a setup or permission problem that no
-- retry can fix. The run stops at once and the user gets the fix steps.
local function isPermissionError(err: string): boolean
	local lower = string.lower(err)
	if string.find(lower, "allow local plugins to create assets", 1, true) then
		return true
	end
	if string.find(lower, "only be used from local plugins", 1, true) then
		return true
	end
	if string.find(lower, "local plugins", 1, true) and string.find(lower, "create assets", 1, true) then
		return true
	end
	if string.find(lower, "notallowed", 1, true) and string.find(lower, "settingoff", 1, true) then
		return true
	end
	return false
end

local function isSetupError(err: string): boolean
	if isPermissionError(err) then
		return true
	end
	if string.find(err, "store plugins", 1, true) then
		return true
	end
	if string.find(err, "not available", 1, true) then
		return true
	end
	if string.find(err, "not enabled", 1, true) then
		return true
	end
	if string.find(err, "UnsupportedContext", 1, true) then
		return true
	end
	return false
end

-- Probe the upload permission without uploading anything. Studio has no
-- read API for the "Allow Local Plugins To Create Assets" setting, so this
-- sends one CreatePlatformContentAsync call with a Folder as the object for
-- an Animation asset. A Folder is not an AnimationClip, so the call can never
-- publish an asset. The setting is checked before the object type, so:
--   NotAllowed / SettingOff  -> setting is off
--   any other method error   -> the call passed the gate, setting is on
--   a string error or success -> rejected before the method ran, unknown
local function probeUploadPermission(): (string, string)
	if not isApiAvailable() then
		return "unknown", "CreatePlatformContentAsync is missing"
	end

	local folder = Instance.new("Folder")
	local ok, err = pcall(function()
		return (AssetService :: any):CreatePlatformContentAsync(folder, Enum.AssetType.Animation, {})
	end)
	folder:Destroy()

	if ok then
		return "unknown", "test call returned normally"
	end
	if type(err) == "table" then
		local code = tostring((err :: any).Code or "")
		local reason = tostring((err :: any).Reason or "")
		local message = tostring((err :: any).Message or "")
		if isPermissionError(message) then
			return "off", code .. " / " .. reason
		end
		if code == "NotAllowed" then
			if reason == "SettingOff" then
				return "off", code .. " / " .. reason
			end
			return "unknown", code .. " / " .. reason
		end
		if code ~= "" then
			return "on", code
		end
		return "unknown", tostring(err)
	end
	local text = tostring(err)
	if isPermissionError(text) then
		return "off", text
	end
	-- String errors are raised before the method runs (bad argument type or
	-- missing capability), so they say nothing about the setting.
	return "unknown", text
end

local function refreshPermission()
	local state, detail = probeUploadPermission()
	permissionState = state
	print(("[RCE Migrator] Upload permission probe: %s (%s)"):format(state, detail))
end

----------------------------------------------------------------------
-- Update check (latest GitHub release)
----------------------------------------------------------------------

-- Accepts "v1.0.4" or "1.0.4" and returns {1, 0, 4}. Returns nil when the
-- text has no version number.
local function parseVersion(text: string): { number }?
	local clean = string.match(text, "(%d+%.%d+%.%d+)")
	if not clean then
		return nil
	end
	local parts: { number } = {}
	for digits in string.gmatch(clean, "%d+") do
		table.insert(parts, tonumber(digits) or 0)
	end
	return parts
end

-- 1 when a is newer, -1 when a is older, 0 when equal, nil when a version
-- cannot be read.
local function compareVersions(a: string, b: string): number?
	local pa = parseVersion(a)
	local pb = parseVersion(b)
	if not pa or not pb then
		return nil
	end
	for i = 1, 3 do
		local x = pa[i] or 0
		local y = pb[i] or 0
		if x > y then
			return 1
		elseif x < y then
			return -1
		end
	end
	return 0
end

local function formatVersion(tag: string): string
	return string.match(tag, "(%d+%.%d+%.%d+)") or tag
end

-- Reads the latest release tag from GitHub. Returns (version, nil) on
-- success or (nil, reason) when GitHub cannot be read.
local function fetchLatestVersion(): (string?, string?)
	local ok, response = pcall(function()
		return HttpService:RequestAsync({
			Url = UPDATE_API_URL,
			Method = "GET",
			Headers = {
				Accept = "application/vnd.github+json",
				["User-Agent"] = "RCEAnimationMigrator/" .. PLUGIN_VERSION,
			},
		})
	end)
	if not ok then
		return nil, tostring(response)
	end
	if type(response) ~= "table" then
		return nil, "unexpected response"
	end
	if not response.Success then
		return nil, ("GitHub returned HTTP %s"):format(tostring(response.StatusCode))
	end
	local bodyOk, data = pcall(function()
		return HttpService:JSONDecode(response.Body)
	end)
	if not bodyOk or type(data) ~= "table" then
		return nil, "could not read the GitHub response"
	end
	local tag = data.tag_name
	if type(tag) ~= "string" or tag == "" then
		return nil, "no release tag on GitHub"
	end
	return formatVersion(tag), nil
end

-- Checks GitHub and sets updateState. A failed check never blocks the
-- migration: it only shows a warning, so the plugin still works offline.
local function refreshUpdate()
	lastUpdateCheck = os.time()
	local latest, err = fetchLatestVersion()
	if latest == nil then
		updateState = "unknown"
		updateDetail = err or "unknown error"
		latestVersion = nil
		print(("[RCE Migrator] Update check failed: %s"):format(updateDetail))
		return
	end
	latestVersion = latest
	local cmp = compareVersions(PLUGIN_VERSION, latest)
	if cmp == nil then
		updateState = "unknown"
		updateDetail = ("could not compare versions (v%s vs v%s)"):format(PLUGIN_VERSION, latest)
	elseif cmp < 0 then
		updateState = "outdated"
		updateDetail = ("you have v%s, latest is v%s"):format(PLUGIN_VERSION, latest)
	else
		updateState = "ok"
		updateDetail = ("v%s is the latest version."):format(PLUGIN_VERSION)
	end
	print(("[RCE Migrator] Update check: %s (%s)"):format(updateState, updateDetail))
end

local function formatDuration(seconds: number): string
	seconds = math.max(0, math.floor(seconds))
	local m = seconds // 60
	local s = seconds % 60
	return ("%d:%02d"):format(m, s)
end

local function findOrCreateAnimationInstance(container: Instance, name: string): Animation
	local existing = container:FindFirstChild(name)
	if existing and existing:IsA("Animation") then
		return existing
	end
	if existing then
		existing:Destroy()
	end

	local anim = Instance.new("Animation")
	anim.Name = name
	anim.Parent = container
	return anim
end

----------------------------------------------------------------------
-- Checks and destination
----------------------------------------------------------------------

local function validateDestination(): (number?, string?)
	if not destinationIsGroup then
		if GAME_OWNER_TYPE == "Group" and GAME_OWNER_ID then
			return nil,
				("This place belongs to Group %d. Publishing to your own account fails. Choose Group and use this Group ID."):format(
					GAME_OWNER_ID
				)
		end
		return nil, nil
	end

	local text = string.gsub(groupIdBox.Text, "%s+", "")
	if text == "" then
		if GAME_OWNER_TYPE == "Group" and GAME_OWNER_ID then
			return nil, ("Enter Group ID %d. This place belongs to that Group."):format(GAME_OWNER_ID)
		end
		return nil, "Enter a Group ID to publish to a Group."
	end

	local id = tonumber(text)
	if not id or id <= 0 or id % 1 ~= 0 then
		return nil, ("Group ID \"%s\" is not a valid number."):format(text)
	end

	if GAME_OWNER_TYPE == "Group" and GAME_OWNER_ID and id ~= GAME_OWNER_ID then
		return nil,
			("This place belongs to Group %d. Publishing to a different owner fails. Use Group ID %d."):format(
				GAME_OWNER_ID,
				GAME_OWNER_ID
			)
	end

	return id, nil
end

local function refreshDestinationButtons()
	if destinationIsGroup then
		groupBtn.BackgroundColor3 = PALETTE.ACCENT
		groupBtn.TextColor3 = PALETTE.ON_ACCENT
		userBtn.BackgroundColor3 = PALETTE.BG
		userBtn.TextColor3 = PALETTE.SUBTEXT
	else
		userBtn.BackgroundColor3 = PALETTE.ACCENT
		userBtn.TextColor3 = PALETTE.ON_ACCENT
		groupBtn.BackgroundColor3 = PALETTE.BG
		groupBtn.TextColor3 = PALETTE.SUBTEXT
	end
	groupRow.Visible = destinationIsGroup
end

local function isReady(): (boolean, string)
	if not isApiAvailable() then
		return false, "CreatePlatformContentAsync is not available. Update Roblox Studio and restart it."
	end
	if updateState == nil then
		return false, "checking for the latest plugin version..."
	end
	if updateState == "outdated" then
		return false,
			("this plugin version (v%s) is old. Update to v%s before you continue: download the latest release from %s, replace your local plugin, then restart Studio. Old versions may not work correctly."):format(
				PLUGIN_VERSION,
				latestVersion or "the latest",
				UPDATE_PAGE_URL
			)
	end
	if permissionState == nil then
		return false, "checking the upload permission..."
	end
	if permissionState == "off" then
		return false,
			'uploads are blocked. Turn on "Allow Local Plugins To Create Assets" in File > Studio Settings > Advanced, then click Re-check.'
	end
	local _, destErr = validateDestination()
	if destErr then
		return false, destErr
	end
	if not resolvePath(ReplicatedFirst, SOURCE_PATH) then
		return false, ("create ReplicatedFirst/%s and add KeyframeSequences."):format(table.concat(SOURCE_PATH, "/"))
	end
	if not scanDone then
		return false, "scanning animations..."
	end
	if #scanEntries == 0 then
		return false, "no KeyframeSequences found to migrate."
	end
	return true, ("Ready to migrate %d animation(s)."):format(#scanEntries)
end

local function refreshChecks()
	-- 1. Publish API and the local-plugin asset permission
	apiOk = isApiAvailable()
	if not apiOk then
		setCheckRow(apiRow, "fail", "AssetService:CreatePlatformContentAsync is missing. Update Roblox Studio, then restart it.")
		apiRow.action.Visible = false
	else
		if permissionState == nil then
			setCheckRow(apiRow, "pending", "Available. Checking the upload permission...")
		elseif permissionState == "off" then
			setCheckRow(
				apiRow,
				"fail",
				'Uploads are blocked. Turn on "Allow Local Plugins To Create Assets" in File > Studio Settings > Advanced, then click Re-check.'
			)
		elseif permissionState == "unknown" then
			setCheckRow(
				apiRow,
				"warn",
				'Available. Could not confirm the upload permission. Make sure "Allow Local Plugins To Create Assets" is on in File > Studio Settings > Advanced.'
			)
		else
			setCheckRow(apiRow, "ok", "Available. Upload permission is on.")
		end
		if apiRow.action.Text ~= "Copied" then
			apiRow.action.Text = "Copy steps"
		end
		apiRow.action.Visible = true
	end

	-- 1b. Plugin version: must be the latest GitHub release
	if updateState == "outdated" then
		setCheckRow(
			updateRow,
			"fail",
			("Update required: %s. Old versions may not work correctly. Download the latest release (%s), replace your local plugin, then restart Studio."):format(
				updateDetail,
				UPDATE_PAGE_URL
			)
		)
	elseif updateState == "ok" then
		setCheckRow(
			updateRow,
			"ok",
			(updateDetail ~= "" and updateDetail or ("v%s is the latest version."):format(PLUGIN_VERSION))
		)
	elseif updateState == "unknown" then
		setCheckRow(
			updateRow,
			"warn",
			("Could not check GitHub for the latest version (%s). You can continue, but old versions may not work correctly."):format(
				updateDetail
			)
		)
	else
		setCheckRow(updateRow, "pending", "Checking GitHub for the latest version...")
	end
	updateRow.action.Visible = updateState == "outdated"
	if updateRow.action.Text ~= "Copied" then
		updateRow.action.Text = "Copy link"
	end

	-- 2. Destination and place ownership
	local groupId, destErr = validateDestination()
	if destErr then
		setCheckRow(destRow, "fail", destErr)
	elseif destinationIsGroup then
		setCheckRow(destRow, "ok", ("Publishing to Group %d."):format(groupId :: number))
	else
		setCheckRow(destRow, "ok", "Publishing to your own account.")
	end
	local showUseGroup = GAME_OWNER_TYPE == "Group" and GAME_OWNER_ID ~= nil and destErr ~= nil
	destRow.action.Visible = showUseGroup
	if showUseGroup then
		destRow.action.Text = "Use this Group"
	end

	-- 3. Source folder
	if resolvePath(ReplicatedFirst, SOURCE_PATH) then
		setCheckRow(sourceRow, "ok", ("Found ReplicatedFirst/%s."):format(table.concat(SOURCE_PATH, "/")))
	else
		setCheckRow(
			sourceRow,
			"fail",
			("Missing. Create ReplicatedFirst/%s and put your KeyframeSequences inside."):format(
				table.concat(SOURCE_PATH, "/")
			)
		)
	end

	-- 4. Scan result
	if not resolvePath(ReplicatedFirst, SOURCE_PATH) then
		setCheckRow(scanRow, "pending", "Waiting for the source folder.")
	elseif not scanDone then
		setCheckRow(scanRow, "pending", "Scanning...")
	elseif #scanEntries > 0 then
		setCheckRow(scanRow, "ok", ("%d animation(s) found and ready."):format(#scanEntries))
	else
		setCheckRow(scanRow, "fail", "No KeyframeSequences found in the source folder. Add some and wait a second.")
	end
end

local function refreshAll()
	refreshChecks()
	refreshDestinationButtons()

	local ready, msg = isReady()
	if ready then
		summaryLabel.Text = msg
		summaryLabel.TextColor3 = PALETTE.SUCCESS
		summaryStroke.Color = PALETTE.SUCCESS
	else
		summaryLabel.Text = "Not ready: " .. msg
		summaryLabel.TextColor3 = PALETTE.WARN
		summaryStroke.Color = PALETTE.BORDER
	end

	startButton.BackgroundColor3 = if ready then PALETTE.ACCENT else PALETTE.ACCENT_DIM
	startButton.TextColor3 = PALETTE.ON_ACCENT

	if destinationIsGroup then
		destinationHintLabel.Text = "Animations are published to a Group. The Group ID must be a group you can publish to."
	else
		destinationHintLabel.Text = "Animations are published to your own account."
	end
end

local function failSummary(text: string)
	summaryLabel.Text = text
	summaryLabel.TextColor3 = PALETTE.ERROR
	summaryStroke.Color = PALETTE.ERROR
	print("[RCE Migrator] " .. text)
end

local function rescan()
	if isRunning then
		return
	end

	local sourceRoot = resolvePath(ReplicatedFirst, SOURCE_PATH)
	if not sourceRoot then
		scanEntries = {}
		scanDone = false
		sourceDirty = false
		refreshAll()
		return
	end

	local found: { ScanEntry } = {}
	findAllKeyframeSequences(sourceRoot, {}, found)
	table.sort(found, function(a, b)
		return table.concat(a.path, "/") < table.concat(b.path, "/")
	end)

	scanEntries = found
	scanDone = true
	sourceDirty = false
	refreshAll()
end

----------------------------------------------------------------------
-- Log
----------------------------------------------------------------------

local logOrderCounter = 0

appendLogLine = function(text: string, colorKey: string?, detailLines: { string }?): Instance
	logOrderCounter += 1
	local container = Instance.new("Frame")
	container.Size = UDim2.new(1, 0, 0, 0)
	container.AutomaticSize = Enum.AutomaticSize.Y
	container.BackgroundTransparency = 1
	container.LayoutOrder = logOrderCounter
	container.Parent = logFrame

	local hasDetail = detailLines ~= nil and #detailLines > 0

	local containerLayout = Instance.new("UIListLayout")
	containerLayout.SortOrder = Enum.SortOrder.LayoutOrder
	containerLayout.Parent = container

	local lineBtn = Instance.new("TextButton")
	lineBtn.Text = (if hasDetail then "\226\150\184 " else "") .. text
	lineBtn.Active = true
	lineBtn.AutoButtonColor = false
	lineBtn.Size = UDim2.new(1, 0, 0, 16)
	lineBtn.AutomaticSize = Enum.AutomaticSize.Y
	lineBtn.BackgroundTransparency = 1
	lineBtn.Font = Enum.Font.Code
	lineBtn.TextSize = 12
	lineBtn.TextXAlignment = Enum.TextXAlignment.Left
	lineBtn.TextWrapped = true
	lineBtn.TextColor3 = PALETTE[colorKey or "TEXT"]
	lineBtn.LayoutOrder = 1
	lineBtn.Parent = container

	if hasDetail then
		local lines = detailLines :: { string }
		local detailLabel = Instance.new("TextLabel")
		detailLabel.Text = table.concat(lines, "\n")
		detailLabel.Size = UDim2.new(1, -16, 0, 0)
		detailLabel.Position = UDim2.new(0, 16, 0, 0)
		detailLabel.AutomaticSize = Enum.AutomaticSize.Y
		detailLabel.BackgroundTransparency = 1
		detailLabel.Font = Enum.Font.Code
		detailLabel.TextSize = 11
		detailLabel.TextXAlignment = Enum.TextXAlignment.Left
		detailLabel.TextWrapped = true
		detailLabel.TextColor3 = PALETTE.SUBTEXT
		detailLabel.Visible = false
		detailLabel.LayoutOrder = 2
		detailLabel.Parent = container

		lineBtn.MouseButton1Click:Connect(function()
			detailLabel.Visible = not detailLabel.Visible
			lineBtn.Text = (if detailLabel.Visible then "\226\150\190 " else "\226\150\184 ") .. text
		end)
	end

	task.defer(function()
		logFrame.CanvasPosition = Vector2.new(0, math.max(0, logFrame.AbsoluteCanvasSize.Y))
	end)

	print(("[RCE Migrator] %s"):format(text))
	return container
end

local function clearLog()
	for _, child in ipairs(logFrame:GetChildren()) do
		if child:IsA("Frame") then
			child:Destroy()
		end
	end
	logOrderCounter = 0
end

----------------------------------------------------------------------
-- Publish + rewire
----------------------------------------------------------------------

-- Error codes that a retry cannot fix. Other errors (RateLimited,
-- UploadFailed, Unknown, network) are temporary and are retried.
local PERMANENT_ERROR_CODES = {
	InvalidArgument = true,
	PermissionDenied = true,
	TooLarge = true,
	UnsupportedContext = true,
}

-- Returns: assetId, errorText, errorCode, retryAfterSeconds
local function publishOnce(kf: KeyframeSequence, animationName: string, groupId: number?): (number?, string?, string?, number?)
	local options: { [string]: any } = {
		Name = animationName,
		Description = "Migrated via RCE Animation Migrator",
	}
	if groupId then
		options.CreatorType = Enum.AssetCreatorType.Group
		options.CreatorId = groupId
	end

	local ok, result = pcall(function()
		return (AssetService :: any):CreatePlatformContentAsync(kf, Enum.AssetType.Animation, options)
	end)

	if ok then
		-- Result is a Content value pinned to the new version:
		-- rbxassetid://<assetId>&version=<n>
		local uri = ""
		if result ~= nil then
			if type(result) == "table" then
				uri = tostring((result :: any).Uri or result)
			else
				uri = tostring((result :: any).Uri or result)
			end
		end
		local id = tonumber(string.match(uri, "rbxassetid://(%d+)"))
		if id then
			permissionState = "on"
			return id, nil, nil, nil
		end
		return nil, "Publish returned no asset ID (got: " .. uri .. ")", nil, nil
	end

	-- Failures are Structured Errors: a table with Code, Message, and
	-- optional Reason / RetryAfter / Retryable.
	if type(result) == "table" then
		local code = tostring((result :: any).Code or "Error")
		local message = tostring((result :: any).Message or "")
		local reason = tostring((result :: any).Reason or "")
		local retryAfter = tonumber((result :: any).RetryAfter)
		local detail = code
		if message ~= "" then
			detail ..= ": " .. message
		end
		if reason ~= "" then
			detail ..= " (" .. code .. " / " .. reason .. ")"
		end
		if code == "NotAllowed" and reason == "SettingOff" then
			permissionState = "off"
		end
		return nil, detail, code, retryAfter
	end
	return nil, tostring(result), nil, nil
end

----------------------------------------------------------------------
-- Migration
----------------------------------------------------------------------

----------------------------------------------------------------------
-- Auto-retry state
----------------------------------------------------------------------

local AUTO_RETRY_MAX_ROUNDS = 30 -- automatic retry rounds before pausing
local AUTO_RETRY_SETUP_DELAY = 10 -- seconds between rounds after a setup error
local AUTO_RETRY_BASE_DELAY = 5 -- seconds before the first retry of failed items

local autoRetryToken = 0
local autoRetryRounds = 0
local autoRetryWaiting = false

local scheduleAutoRetry: (number, boolean) -> ()
local runMigration: ({ ScanEntry }, string) -> boolean

-- Stops a waiting auto-retry without touching the run view.
local function stopAutoRetryVisual()
	autoRetryToken += 1
	autoRetryWaiting = false
end

local function startMigration(entries: { ScanEntry }, label: string)
	if isRunning then
		return
	end

	-- Re-check everything up front so a broken state can never fail silently.
	local groupId, destErr = validateDestination()
	if destErr then
		failSummary("Cannot start: " .. destErr)
		return
	end
	if not isApiAvailable() then
		failSummary("Cannot start: CreatePlatformContentAsync is not available. Update Roblox Studio and restart it.")
		return
	end
	if #entries == 0 then
		failSummary("Cannot start: there are no animations to migrate.")
		return
	end

	local destOk, destRootOrErr = pcall(function()
		return ensureFolderPath(ReplicatedStorage, DEST_PATH)
	end)
	if not destOk then
		failSummary("Cannot start: could not create the destination folder: " .. tostring(destRootOrErr))
		return
	end
	local destRoot = destRootOrErr :: Instance

	stopAutoRetryVisual()
	isRunning = true
	cancelRequested = false

	-- Show the run view right away so the user sees that work started.
	clearLog()
	setProgress(0)
	runStatusLabel.Text = "Starting migration..."
	runStatusLabel.TextColor3 = PALETTE.TEXT
	successValue.Text = "0"
	failedValue.Text = "0"
	remainingValue.Text = tostring(#entries)
	retriesValue.Text = "0"
	elapsedLabel.Text = "Elapsed: 0:00"
	cancelButton.Visible = true
	retryButton.Visible = false
	backButton.Visible = false
	showRunView()

	local total = #entries
	local targetText = if destinationIsGroup then ("Group " .. tostring(groupId)) else "your own account"
	appendLogLine(
		("Starting %s of %d animation(s), up to %d at a time. Destination: %s."):format(
			label,
			total,
			math.min(MAX_PARALLEL, total),
			targetText
		),
		"TEXT"
	)

	local successCount = 0
	local failedCount = 0
	local interruptedCount = 0
	local completedCount = 0
	local retryingCount = 0
	local totalRetryAttempts = 0
	local stopReason: string? = nil
	local newPending: { ScanEntry } = {}
	local itemErrors: { [string]: { string } } = {}
	local startTime = os.clock()

	local function updateStats()
		local elapsed = os.clock() - startTime
		successValue.Text = tostring(successCount)
		failedValue.Text = tostring(failedCount)
		remainingValue.Text = tostring(math.max(0, total - completedCount))
		retriesValue.Text = tostring(totalRetryAttempts)
		elapsedLabel.Text = ("Elapsed: %s    Retrying now: %d"):format(formatDuration(elapsed), retryingCount)
	end

	local function updateProgress()
		setProgress(total > 0 and (completedCount / total) or 1)
		updateStats()
		if cancelRequested then
			runStatusLabel.Text = ("Cancelling... %d of %d complete"):format(completedCount, total)
			runStatusLabel.TextColor3 = PALETTE.WARN
		elseif retryingCount > 0 then
			runStatusLabel.Text = ("Migrating... %d of %d complete (%d retrying)"):format(
				completedCount,
				total,
				retryingCount
			)
			runStatusLabel.TextColor3 = PALETTE.TEXT
		else
			runStatusLabel.Text = ("Migrating... %d of %d complete"):format(completedCount, total)
			runStatusLabel.TextColor3 = PALETTE.TEXT
		end
		task.defer(resizeRunLog)
	end

	updateStats()

	local function publishUntilSuccess(
		kf: KeyframeSequence,
		animationName: string,
		displayPath: string
	): (number?, string, number, boolean)
		local errList = itemErrors[displayPath]
		if not errList then
			errList = {}
			itemErrors[displayPath] = errList
		end

		local countedRetrying = false
		local lastErr = "Unknown error"
		local attempt = 0
		local finalAttempts = 0

		while true do
			if stopReason or cancelRequested then
				if countedRetrying then
					retryingCount -= 1
				end
				return nil, stopReason or lastErr, attempt, true
			end

			attempt += 1
			finalAttempts = attempt
			local assetId, err, code, retryAfter = publishOnce(kf, animationName, groupId)
			if assetId then
				if countedRetrying then
					retryingCount -= 1
				end
				return assetId, "", attempt, false
			end

			lastErr = err or "Unknown error"
			totalRetryAttempts += 1
			table.insert(errList, ("Attempt %d: %s"):format(attempt, lastErr))
			if not countedRetrying then
				countedRetrying = true
				retryingCount += 1
			end
			updateProgress()

			-- Setup or permission problem: no retry can fix it. Stop the
			-- whole run at once and tell the user exactly what to change.
			if isSetupError(lastErr) then
				if isPermissionError(lastErr) then
					permissionState = "off"
				end
				if not stopReason then
					stopReason = lastErr
					appendLogLine(
						"STOPPED: " .. lastErr,
						"ERROR",
						{
							"Fix: enable \"Allow Local Plugins To Create Assets\" in File > Studio Settings > Advanced.",
							"The plugin retries automatically. You can also press Retry now.",
						}
					)
				end
				break
			end

			-- Permanent error: more attempts will not help this animation.
			local permanent = code ~= nil and PERMANENT_ERROR_CODES[code] == true
			if permanent or attempt >= MAX_ATTEMPTS then
				break
			end

			-- Temporary error (rate limit, network, unknown): wait and retry
			-- inside this run. A rate limit can ask for a specific wait.
			local delay: number
			if code == "RateLimited" and retryAfter ~= nil and retryAfter > 0 then
				delay = math.min(60, retryAfter)
			else
				delay = math.min(RETRY_MAX_DELAY, RETRY_BASE_DELAY * (2 ^ (attempt - 1)))
			end
			appendLogLine(("%s - retry %d/%d in %ds"):format(displayPath, attempt, MAX_ATTEMPTS, delay), "WARN")
			local waited = 0
			while waited < delay do
				if cancelRequested then
					break
				end
				local step = math.min(0.25, delay - waited)
				task.wait(step)
				waited += step
			end
		end

		if countedRetrying then
			retryingCount -= 1
		end
		if stopReason or cancelRequested then
			return nil, stopReason or lastErr, finalAttempts, true
		end
		return nil, lastErr, finalAttempts, false
	end

	local function processEntry(entry: ScanEntry, index: number)
		local relPath = entry.path
		local kf = entry.kf
		local kfName = relPath[#relPath]
		local folderParts = table.clone(relPath)
		table.remove(folderParts, #folderParts)
		local displayPath = table.concat(relPath, "/")

		local assetId, lastErr, attempts, wasCancelled = publishUntilSuccess(kf, kfName, displayPath)

		if wasCancelled then
			interruptedCount += 1
			table.insert(newPending, entry)
			if not stopReason then
				appendLogLine(
					("[%d/%d] CANCELLED %s (was on attempt %d)"):format(index, total, displayPath, attempts),
					"WARN",
					itemErrors[displayPath]
				)
			end
		elseif not assetId then
			failedCount += 1
			table.insert(newPending, entry)
			appendLogLine(
				("[%d/%d] FAILED %s - %s (after %d attempt(s))"):format(
					index,
					total,
					displayPath,
					tostring(lastErr),
					attempts
				),
				"ERROR",
				itemErrors[displayPath]
			)
		else
			local destFolder = ensureFolderPath(destRoot, folderParts)
			local animInstance = findOrCreateAnimationInstance(destFolder, kfName)
			local oldId = animInstance.AnimationId
			animInstance.AnimationId = ("rbxassetid://%d"):format(assetId)
			successCount += 1
			local retrySuffix = if attempts > 1 then (" (%d attempts)"):format(attempts) else ""
			appendLogLine(
				("[%d/%d] OK %s (%s -> rbxassetid://%d)%s"):format(
					index,
					total,
					displayPath,
					if oldId ~= "" then oldId else "empty",
					assetId,
					retrySuffix
				),
				"SUCCESS",
				itemErrors[displayPath]
			)
		end

		completedCount += 1
		updateProgress()
		return assetId ~= nil
	end

	-- Small worker pool: up to MAX_PARALLEL animations upload at the same
	-- time. Each worker waits PUBLISH_INTERVAL after a success before it
	-- takes the next entry, so the batch stays under Roblox's rate limit
	-- but runs fast. Cancelling stops the workers and the short waits.
	local nextIndex = 0
	local activeWorkers = 0
	local workerCount = math.min(MAX_PARALLEL, total)

	for _ = 1, workerCount do
		activeWorkers += 1
		task.spawn(function()
			while true do
				if stopReason or cancelRequested then
					break
				end
				nextIndex += 1
				local index = nextIndex
				if index > total then
					break
				end
				local entry = entries[index]
				local ok, succeededOrErr = pcall(processEntry, entry, index)
				if not ok then
					failedCount += 1
					table.insert(newPending, entry)
					completedCount += 1
					appendLogLine(
						("[%d/%d] FAILED %s - internal error: %s"):format(
							index,
							total,
							table.concat(entry.path, "/"),
							tostring(succeededOrErr)
						),
						"ERROR"
					)
					updateProgress()
				elseif succeededOrErr == true and not stopReason and not cancelRequested then
					local waited = 0
					while waited < PUBLISH_INTERVAL do
						if cancelRequested then
							break
						end
						task.wait(math.min(0.1, PUBLISH_INTERVAL - waited))
						waited += 0.1
					end
				end
			end
			activeWorkers -= 1
		end)
	end

	-- Wait until every worker has finished (success, failure, or cancel).
	while activeWorkers > 0 do
		task.wait(0.05)
	end

	-- Entries that no worker took because of a cancel or stop stay pending.
	while nextIndex < total do
		nextIndex += 1
		interruptedCount += 1
		table.insert(newPending, entries[nextIndex])
		completedCount += 1
	end
	updateProgress()

	local wasCancelled = cancelRequested
	local stopped = stopReason ~= nil
	unfinishedEntries = newPending
	isRunning = false
	cancelRequested = false

	local summaryText: string
	local summaryColor: string
	local pendingCount = #newPending
	if stopped then
		summaryText = (
			"Stopped: uploads are not allowed yet. Enable \"Allow Local Plugins To Create Assets\" in "
			.. "File > Studio Settings > Advanced. The plugin tries again automatically."
		)
		summaryColor = "ERROR"
		runStatusLabel.TextColor3 = PALETTE.ERROR
	elseif wasCancelled then
		summaryText = ("Cancelled. %d succeeded, %d unfinished."):format(successCount, interruptedCount)
		summaryColor = "WARN"
		runStatusLabel.TextColor3 = PALETTE.WARN
	elseif failedCount > 0 then
		summaryText = ("Finished with errors. %d succeeded, %d failed. Open the terminal to see details."):format(
			successCount,
			failedCount
		)
		summaryColor = "ERROR"
		runStatusLabel.TextColor3 = PALETTE.ERROR
	else
		summaryText = ("Migration complete. %d animation(s) published and updated."):format(successCount)
		summaryColor = "SUCCESS"
		runStatusLabel.TextColor3 = PALETTE.SUCCESS
	end

	runStatusLabel.Text = summaryText
	updateStats()
	appendLogLine(summaryText, summaryColor)
	backButton.Visible = true
	retryButton.Visible = pendingCount > 0
	retryButton.Text = ("Retry now (%d)"):format(pendingCount)
	cancelButton.Visible = false
	task.defer(resizeRunLog)
	print("[RCE Migrator] " .. summaryText)

	if pendingCount == 0 or not stopped or wasCancelled then
		autoRetryRounds = 0
	else
		-- Only a setup error (upload permission off) retries on its own.
		-- Items that used all their attempts stay failed until Retry now.
		scheduleAutoRetry(pendingCount, true)
	end
end

runMigration = function(entries: { ScanEntry }, label: string): boolean
	if isRunning then
		return false
	end
	local ok, err = pcall(startMigration, entries, label)
	if not ok then
		isRunning = false
		cancelRequested = false
		showRunView()
		runStatusLabel.Text = "Migration failed: " .. tostring(err)
		runStatusLabel.TextColor3 = PALETTE.ERROR
		runStatusLabel.AutomaticSize = Enum.AutomaticSize.Y
		cancelButton.Visible = false
		retryButton.Visible = false
		backButton.Visible = true
		appendLogLine("Migration failed: " .. tostring(err), "ERROR")
		task.defer(resizeRunLog)
	end
	return ok
end

scheduleAutoRetry = function(pendingCount: number, setupError: boolean)
	autoRetryRounds += 1
	if autoRetryRounds > AUTO_RETRY_MAX_ROUNDS then
		autoRetryRounds = 0
		runStatusLabel.Text = (
			"Auto-retry stopped after %d tries. Click Retry now (%d) to try again."
		):format(AUTO_RETRY_MAX_ROUNDS, pendingCount)
		runStatusLabel.TextColor3 = PALETTE.WARN
		appendLogLine(runStatusLabel.Text, "WARN")
		return
	end

	autoRetryToken += 1
	local myToken = autoRetryToken
	autoRetryWaiting = true
	local delay = if setupError
		then AUTO_RETRY_SETUP_DELAY
		else math.min(RETRY_MAX_DELAY, AUTO_RETRY_BASE_DELAY * (2 ^ (autoRetryRounds - 1)))

	local baseText = if setupError
		then "Waiting for upload permission. Turn on \"Allow Local Plugins To Create Assets\" in File > Studio Settings > Advanced."
		else "Some animations failed. The plugin will try them again."
	appendLogLine(("%s Auto-retry #%d in %ds."):format(baseText, autoRetryRounds, delay), "WARN")
	cancelButton.Visible = true

	task.spawn(function()
		local remaining = delay
		while remaining > 0 do
			if autoRetryToken ~= myToken then
				return
			end
			runStatusLabel.Text = ("%s\nAuto-retry in %ds. (Press Cancel to stop.)"):format(baseText, remaining)
			runStatusLabel.TextColor3 = if setupError then PALETTE.ERROR else PALETTE.WARN
			task.wait(1)
			remaining -= 1
		end
		if autoRetryToken ~= myToken or isRunning then
			return
		end
		autoRetryWaiting = false
		if #unfinishedEntries == 0 then
			return
		end
		runMigration(table.clone(unfinishedEntries), ("auto-retry %d"):format(autoRetryRounds))
	end)
end

local function spawnMigration(entries: { ScanEntry }, label: string)
	if isRunning then
		return
	end
	task.spawn(function()
		runMigration(entries, label)
	end)
end

----------------------------------------------------------------------
-- Button wiring
----------------------------------------------------------------------

local API_STEPS = table.concat({
	"1. In Roblox Studio open File > Studio Settings > Advanced.",
	"2. Turn on \"Allow Local Plugins To Create Assets\".",
	"3. If uploads still fail, restart Studio and reopen this place.",
}, "\n")

onClick(apiRow.action, function()
	local copied = pcall(function()
		(setclipboard :: any)(API_STEPS)
	end)
	if copied then
		apiRow.action.Text = "Copied"
		task.delay(2, function()
			if apiRow.action.Parent ~= nil then
				apiRow.action.Text = "Copy steps"
			end
		end)
	else
		print("[RCE Migrator] " .. API_STEPS)
	end
end)

onClick(updateRow.action, function()
	local copied = pcall(function()
		(setclipboard :: any)(UPDATE_PAGE_URL)
	end)
	if copied then
		updateRow.action.Text = "Copied"
		task.delay(2, function()
			if updateRow.action.Parent ~= nil then
				updateRow.action.Text = "Copy link"
			end
		end)
	else
		print("[RCE Migrator] " .. UPDATE_PAGE_URL)
	end
end)

onClick(destRow.action, function()
	if not GAME_OWNER_ID then
		return
	end
	destinationIsGroup = true
	setSetting("RCEAnimationMigrator_UploadIsGroup", true)
	groupIdBox.Text = tostring(GAME_OWNER_ID)
	setSetting("RCEAnimationMigrator_GroupId", groupIdBox.Text)
	refreshAll()
end)

onClick(userBtn, function()
	destinationIsGroup = false
	setSetting("RCEAnimationMigrator_UploadIsGroup", false)
	refreshAll()
end)

onClick(groupBtn, function()
	destinationIsGroup = true
	setSetting("RCEAnimationMigrator_UploadIsGroup", true)
	refreshAll()
end)

groupIdBox:GetPropertyChangedSignal("Text"):Connect(function()
	setSetting("RCEAnimationMigrator_GroupId", groupIdBox.Text)
	refreshAll()
end)

onClick(recheckButton, function()
	task.spawn(function()
		refreshPermission()
		refreshUpdate()
		if sourceDirty or not scanDone then
			rescan()
		else
			refreshAll()
		end
	end)
end)

onClick(startButton, function()
	if isRunning then
		return
	end
	if sourceDirty or not scanDone then
		rescan()
	end
	refreshAll()

	local ready, msg = isReady()
	if not ready then
		failSummary("Cannot start: " .. msg)
		return
	end

	local groupId, destErr = validateDestination()
	if destErr then
		failSummary("Cannot start: " .. destErr)
		return
	end

	local targetText = if destinationIsGroup then ("Group %d"):format(groupId :: number) else "your own account"
	confirmBody.Text = (
		"This will publish %d animation(s) to %s.\n\n"
		.. "Each new asset ID replaces the matching AnimationId under ReplicatedStorage/%s.\n\n"
		.. "This publishes to Roblox and cannot be undone. Start now?"
	):format(#scanEntries, targetText, table.concat(DEST_PATH, "/"))
	confirmOverlay.Visible = true
end)

onClick(confirmCancelButton, function()
	confirmOverlay.Visible = false
end)

onClick(confirmStartButton, function()
	confirmOverlay.Visible = false
	if isRunning then
		return
	end
	if #scanEntries == 0 then
		failSummary("Cannot start: there are no animations to migrate.")
		return
	end
	stopAutoRetryVisual()
	autoRetryRounds = 0
	spawnMigration(table.clone(scanEntries), "migration")
end)

onClick(terminalToggleButton, function()
	setTerminalVisible(not terminalPanel.Visible)
end)

onClick(cancelButton, function()
	if autoRetryWaiting and not isRunning then
		stopAutoRetryVisual()
		cancelButton.Visible = false
		runStatusLabel.Text = ("Auto-retry stopped. Click Retry now (%d) to continue."):format(#unfinishedEntries)
		runStatusLabel.TextColor3 = PALETTE.WARN
		appendLogLine("Auto-retry stopped by user.", "WARN")
		return
	end
	if isRunning and not cancelRequested then
		cancelRequested = true
		appendLogLine("Cancel requested. Stopping after current attempts...", "WARN")
		runStatusLabel.Text = "Cancelling..."
		runStatusLabel.TextColor3 = PALETTE.WARN
	end
end)

onClick(retryButton, function()
	if isRunning then
		return
	end
	if #unfinishedEntries == 0 then
		retryButton.Visible = false
		return
	end
	stopAutoRetryVisual()
	autoRetryRounds = 0
	retryButton.Visible = false
	spawnMigration(table.clone(unfinishedEntries), "retry")
end)

onClick(backButton, function()
	if autoRetryWaiting and not isRunning then
		stopAutoRetryVisual()
		cancelButton.Visible = false
		retryButton.Visible = #unfinishedEntries > 0
	end
	showMainView()
	if sourceDirty or not scanDone then
		rescan()
	else
		refreshAll()
	end
end)

----------------------------------------------------------------------
-- Automatic refresh wiring
----------------------------------------------------------------------

-- Watch the place for source changes; rescan automatically when idle.
ReplicatedFirst.DescendantAdded:Connect(function()
	sourceDirty = true
end)
ReplicatedFirst.DescendantRemoved:Connect(function()
	sourceDirty = true
end)

widget:GetPropertyChangedSignal("Enabled"):Connect(function()
	if widget.Enabled and not isRunning then
		task.spawn(function()
			refreshPermission()
			if updateState == nil or (os.time() - lastUpdateCheck) > UPDATE_CHECK_COOLDOWN then
				refreshUpdate()
			end
			if sourceDirty or not scanDone then
				rescan()
			else
				refreshAll()
			end
		end)
	end
end)

-- Light background check: picks up source changes and API availability.
task.spawn(function()
	while true do
		task.wait(1)
		if widget.Enabled and not isRunning and mainView.Visible and not confirmOverlay.Visible then
			if sourceDirty then
				rescan()
			end
			if not apiOk and isApiAvailable() then
				refreshAll()
			end
		end
	end
end)

----------------------------------------------------------------------
-- Initial state
----------------------------------------------------------------------

refreshDestinationButtons()
rescan()
task.spawn(function()
	refreshPermission()
	refreshUpdate()
	if widget.Enabled and not isRunning and mainView.Visible then
		refreshAll()
	end
end)

-- Save the auto-filled group ID when a group-owned place fills it in.
if destinationIsGroup and groupIdBox.Text ~= "" then
	setSetting("RCEAnimationMigrator_GroupId", groupIdBox.Text)
end

print("[RCE Migrator] Plugin loaded. Open the panel from the Plugins toolbar.")
