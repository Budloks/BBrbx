--!native
--!strict
--!optimize 2

local State = require(script.Parent.Parent.state)
local Fusion = require(script.Parent.Parent.Packages.Fusion)

local New = Fusion.New
local Children = Fusion.Children
local OnChange = Fusion.OnChange
local OnEvent = Fusion.OnEvent
local Value = Fusion.Value
local Computed = Fusion.Computed
local Observer = Fusion.Observer
local Spring = Fusion.Spring

local StudioComponents = script.Parent.Parent.Components:FindFirstChild("StudioComponents")
local Label = require(StudioComponents.Label)
local Checkbox = require(StudioComponents.Checkbox)
local StudioComponentsUtil = StudioComponents:FindFirstChild("Util")
local themeProvider = require(StudioComponentsUtil.themeProvider)
local PlaybackControls = require(script.Parent.Components.PlaybackControls)
local Logo = require(script.Parent.Components.Logo)
local Kit = require(script.Parent.Kit)

local SharedComponents = {}

function SharedComponents.AnimatedHintLabel(props: {
	Text: any,
	Size: UDim2,
	TextWrapped: boolean,
	LayoutOrder: number,
	ClipsDescendants: boolean,
	Visible: boolean,
	TextTransparency: any,
	RichText: boolean?,
})
	local activeHint = props.Text
	local displayedText = Value(activeHint:get())

	Observer(activeHint):onChange(function()
		if activeHint:get() ~= "" then
			displayedText:set(activeHint:get())
		end
	end)

	local isVisible = Computed(function()
		return activeHint:get() ~= ""
	end)

	local height = Spring(Computed(function()
		return isVisible:get() and 50 or 0
	end), 20)

	local transparency = Spring(Computed(function()
		return isVisible:get() and 0 or 1
	end), 20)

	return Label({
		Text = displayedText,
		TextWrapped = true,
		RichText = props.RichText,
		Size = Computed(function()
			return UDim2.new(1, 0, 0, height:get())
		end),
		LayoutOrder = props.LayoutOrder,
		TextTransparency = transparency,
		ClipsDescendants = true,
	})
end

function SharedComponents.createHeaderUI(services: any?)
	local headerChildren = {
		_Layout = New("UIListLayout")({
			SortOrder = Enum.SortOrder.LayoutOrder,
			Padding = UDim.new(0, 6),
		}),
		_Padding = New("UIPadding")({
			PaddingLeft = UDim.new(0, 10),
			PaddingRight = UDim.new(0, 10),
			PaddingTop = UDim.new(0, 8),
			PaddingBottom = UDim.new(0, 8),
		}),
		_Logo = Logo({ LayoutOrder = 0 }),
		_RigName = Label({
			LayoutOrder = 1,
			Text = "Select a rig (model with a Humanoid or AnimationController) in the Explorer.",
			TextWrapped = true,
			Visible = Computed(function()
				return not State.activeRigExists:get()
			end),
			TextColor3 = themeProvider:GetColor(Enum.StudioStyleGuideColor.DimmedText),
			TextXAlignment = Enum.TextXAlignment.Left,
		}),
		_LockSelection = Checkbox({
			LayoutOrder = 2,
			Text = "Lock rig selection",
			Value = State.isSelectionLocked,
		}),
		-- BB fork: scrolls past a few lines instead of pushing the plugin off screen
		_Warnings = Kit.ScrollText({
			LayoutOrder = 4,
			MaxHeight = 110,
			TextSize = 14,
			Text = Computed(function()
				local warnings = State.activeWarnings:get()
				return table.concat(warnings, "\n")
			end),
			Visible = Computed(function()
				return #State.activeWarnings:get() > 0
			end),
			Color = themeProvider:GetColor(Enum.StudioStyleGuideColor.WarningText),
		}),
	}

	if services then
		headerChildren._Playback = PlaybackControls.createHeaderPlayback(services, 3)
		-- Play/Upload: saved animations right under the player
		local PlayerTab = require(script.Parent.Tabs.PlayerTab)
		headerChildren._Saved = PlayerTab.savedStrip(services, 5, Computed(function()
			return State.activeTab:get() == "Play/Upload" and State.activeRigExists:get()
		end))
	end

	return New("Frame")({
		LayoutOrder = 0,
		Size = UDim2.new(1, 0, 0, 0),
		AutomaticSize = Enum.AutomaticSize.Y,
		BackgroundTransparency = 1,
		[Children] = headerChildren,
	})
end

return SharedComponents
