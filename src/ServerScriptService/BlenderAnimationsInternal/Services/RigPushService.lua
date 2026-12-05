--!strict

-- BB fork: Synchronise — make the Studio rig match the Blender armature.
--
-- Blender reports every exported bone with its rest relative to its Roblox
-- parent (exactly the value of Bone.CFrame, or a Motor6D C0 with C1 = I).
-- This service creates missing channels, updates rests you edited in Blender,
-- then tells Blender which channels now exist so it stamps those bones and
-- exports them 1:1 from then on.
--
-- Skinned bones are never created or moved here: moving a skinned Bone in
-- Roblox drags its mesh. Those come in with "Export Deform" + "Append deform mesh".

local ChangeHistoryService = game:GetService("ChangeHistoryService")

local State = require(script.Parent.Parent.state)
local BranchScaler = require(script.Parent.BranchScaler)

local RigPushService = {}

-- Rest frames closer than this are the same (studs / radians)
local function differs(a: CFrame, b: CFrame): boolean
	if (a.Position - b.Position).Magnitude > 1e-3 then
		return true
	end
	local _, angle = (a:Inverse() * b):ToAxisAngle()
	return math.abs(angle) > math.rad(0.1)
end
RigPushService.__index = RigPushService

export type PushSummary = {
	ok: boolean,
	message: string,
	created: { string },
	updated: { string },
	skippedSkinned: { string },
	failed: { string },
}

function RigPushService.new(rigManager: any, blenderSyncManager: any)
	local self = setmetatable({}, RigPushService)
	self.rigManager = rigManager
	self.blenderSyncManager = blenderSyncManager
	return self
end

local function summary(ok: boolean, message: string): PushSummary
	return { ok = ok, message = message, created = {}, updated = {}, skippedSkinned = {}, failed = {} }
end

local function cframeFrom(components: { number }): CFrame
	return CFrame.new(table.unpack(components))
end

-- Channels sorted so every parent comes before its children
local function topoSort(channels: { any }): { any }
	local byName = {}
	for _, ch in ipairs(channels) do
		byName[ch.name] = ch
	end
	local ordered, visited = {}, {}
	local function visit(ch: any, depth: number)
		if visited[ch.name] or depth > 512 then
			return
		end
		visited[ch.name] = true
		local parent = ch.parent and byName[ch.parent]
		if parent then
			visit(parent, depth + 1)
		end
		table.insert(ordered, ch)
	end
	for _, ch in ipairs(channels) do
		visit(ch, 0)
	end
	return ordered
end

function RigPushService:_findChannel(name: string?, created: { [string]: Instance }): (Instance?, any?)
	if not name then
		return nil, nil
	end
	if created[name] then
		return created[name], nil
	end
	local rig = State.activeRig
	local rigPart = rig and rig.bones and rig.bones[name]
	if rigPart and rigPart.part then
		return rigPart.part, rigPart
	end
	return nil, nil
end

-- Studio joint offsets of a channel: (own side, other side), own = the side
-- that hangs the part on its parent (C0 when the parent is Part0).
local function jointSides(rigPart: any): (CFrame?, CFrame?)
	local joint = rigPart and rigPart.joint
	if not joint or not joint:IsA("JointInstance") then
		return nil, nil
	end
	local j = joint :: JointInstance
	if rigPart.jointParentIsPart0 then
		return j.C0, j.C1
	end
	return j.C1, j.C0
end

-- A branch (a weapon under its RootPart) whose children all sit k times as
-- far from it in Blender as in Studio, with the same rotations: the branch is
-- a different SIZE, not posed differently. Moving the joints alone would
-- leave the meshes at the old size, so the caller scales the whole branch.
local function uniformScaleOf(rootName: string, channels: { any }): number?
	local rig = State.activeRig
	if not rig or not rig.bones then
		return nil
	end
	local pairsList = {}
	for _, ch in ipairs(channels) do
		if ch.parent ~= rootName or type(ch.rel) ~= "table" then
			continue
		end
		local rigPart = rig.bones[ch.name]
		if not rigPart or not rigPart.parent or not rigPart.parent.part or rigPart.parent.part.Name ~= rootName then
			continue
		end
		local own = jointSides(rigPart)
		if not own then
			continue
		end
		local blender = cframeFrom(ch.rel)
		local _, angle = ((own :: CFrame):Inverse() * blender):ToAxisAngle()
		if math.abs(angle) > math.rad(0.5) then
			return nil -- rotated differently: not a plain resize
		end
		local studioPos = (own :: CFrame).Position
		if studioPos.Magnitude > 0.05 then
			table.insert(pairsList, { studio = studioPos, blender = blender.Position })
		end
	end
	if #pairsList < 3 then
		return nil
	end
	local ratios = {}
	for _, pr in ipairs(pairsList) do
		table.insert(ratios, pr.blender.Magnitude / pr.studio.Magnitude)
	end
	table.sort(ratios)
	local k = ratios[math.floor((#ratios + 1) / 2)]
	if math.abs(k - 1) < 0.003 then
		return nil
	end
	for _, pr in ipairs(pairsList) do
		if (pr.blender - pr.studio * k).Magnitude > 0.005 + 0.003 * pr.blender.Magnitude then
			return nil
		end
	end
	return k
end

function RigPushService:pushRig(): PushSummary
	local rigModel = State.activeRigModel
	if not rigModel or not State.activeRig then
		return summary(false, "Select a rig first")
	end
	-- Parts may have been added or deleted outside the plugin since the rig
	-- was read; rebuild it so missing channels are created again.
	self.rigManager:setRig(rigModel)
	if not State.activeRig then
		return summary(false, "Could not read the rig")
	end
	local sync = self.blenderSyncManager
	local connection = sync.blenderConnectionService
	local port = State.serverPort:get()
	local armature = sync:resolveArmatureName()

	local ok, layout, err = connection:BBRequest(port, "GET", "/bb/rig_layout", { armature = armature })
	if not ok then
		return summary(false, err or "Blender did not answer")
	end

	local result = summary(true, "")
	local created: { [string]: Instance } = {}
	local applied = {}
	local rescaled: { string } = {}
	local scaledNotes: { string } = {}

	local recording = ChangeHistoryService:TryBeginRecording("BBrbx: Synchronise rig")
	local okApply, applyErr = pcall(function()
		-- Branches scaled in Blender ("Scale with children") first: the rests
		-- Blender reports below already have the new size.
		for _, entry in ipairs(layout.rescale or {}) do
			local okScale, info
			if entry.kind == "set" then
				okScale, info = BranchScaler.scaleSet(rigModel, entry)
			else
				okScale, info = BranchScaler.scale(rigModel, State.activeRig, entry)
			end
			if okScale then
				local r = info :: any
				table.insert(rescaled, entry.id)
				table.insert(
					scaledNotes,
					string.format(
						"scaled %s x%s (%d parts, %d saved animations)",
						tostring(entry.source or entry.root),
						tostring(entry.factor),
						r.parts,
						r.animations
					)
				)
			else
				table.insert(result.failed, "scale " .. tostring(entry.root) .. ": " .. tostring(info))
			end
		end
		-- A branch that is a different size in Blender (Studio model scaled to
		-- 0.7, Blender at 0.72): scale it whole, meshes and saved animations
		-- included, instead of only moving its joints.
		local sortedChannels = topoSort(layout.channels or {})
		for _, ch in ipairs(sortedChannels) do
			local rigPart = State.activeRig and State.activeRig.bones and State.activeRig.bones[ch.name]
			if not rigPart or not rigPart.part or not rigPart.part:IsA("BasePart") or not rigPart.joint then
				continue
			end
			local k = uniformScaleOf(ch.name, sortedChannels)
			if k then
				local okScale, info = BranchScaler.scale(rigModel, State.activeRig, { root = ch.name, factor = k })
				if okScale then
					local r = info :: any
					table.insert(
						scaledNotes,
						string.format("resized %s x%.4g to match Blender (%d parts, %d saved animations)", ch.name, k, r.parts, r.animations)
					)
				else
					table.insert(result.failed, "resize " .. ch.name .. ": " .. tostring(info))
				end
			end
		end

		for _, ch in ipairs(sortedChannels) do
			if not ch.parent then
				continue -- root (PrimaryPart) is never touched
			end
			local rel = cframeFrom(ch.rel)
			local existing, rigPart = self:_findChannel(ch.name, created)

			if existing then
				if not rigPart then
					continue
				end
				-- BB fork: update the rest when Blender's differs from Studio's, not
				-- only when it was edited in Blender: a rig imported from another
				-- model (a "downed" R6 with its own RootJoint) must match too, or the
				-- animation plays with that part turned/offset.
				local c1 = if type(ch.c1) == "table" and #ch.c1 >= 12 then cframeFrom(ch.c1) else nil
				-- Re-parented in Blender (a magazine moved from the gun to the root so
				-- the hand can carry it): hang the Studio joint on the same parent, or
				-- its animation plays relative to the wrong part.
				local studioParent = rigPart.parent and rigPart.parent.part
				local joint = rigPart.joint
				if
					ch.parent
					and studioParent
					and studioParent.Name ~= ch.parent
					and joint
					and joint:IsA("JointInstance")
					and not existing:IsA("Bone")
				then
					local newParent = self:_findChannel(ch.parent, created)
					if newParent and newParent:IsA("BasePart") and newParent ~= existing then
						local j = joint :: JointInstance
						if rigPart.jointParentIsPart0 then
							j.Part0 = newParent :: BasePart
							j.C0, j.C1 = rel, c1 or j.C1
						else
							j.Part1 = newParent :: BasePart
							j.C1, j.C0 = rel, c1 or j.C0
						end
						table.insert(result.updated, ch.name .. " (now on " .. ch.parent .. ")")
						table.insert(applied, { name = ch.name, blender_name = ch.blender_name, kind = j.ClassName })
						continue
					end
				end
				if existing:IsA("Bone") then
					if ch.skinned then
						if ch.rest_changed then
							table.insert(result.skippedSkinned, ch.name)
						end
					elseif ch.rest_changed or differs((existing :: Bone).CFrame, rel) then
						(existing :: Bone).CFrame = rel
						table.insert(result.updated, ch.name)
						table.insert(applied, { name = ch.name, blender_name = ch.blender_name, kind = "Bone" })
					end
				else
					local joint = rigPart.joint
					-- Motor6D or Weld (welded gun parts have a rest too)
					if joint and joint:IsA("JointInstance") then
						local motor = joint :: JointInstance
						local own, other = motor.C0, motor.C1
						if not rigPart.jointParentIsPart0 then
							own, other = motor.C1, motor.C0
						end
						local wantOther = c1 or other
						if ch.rest_changed or differs(own, rel) or differs(other, wantOther) then
							if rigPart.jointParentIsPart0 then
								motor.C0, motor.C1 = rel, wantOther
							else
								motor.C1, motor.C0 = rel, wantOther
							end
							table.insert(result.updated, ch.name)
							table.insert(applied, { name = ch.name, blender_name = ch.blender_name, kind = motor.ClassName })
						end
					elseif ch.rest_changed then
						table.insert(result.failed, ch.name .. " (not a Motor6D/Weld/Bone, can't update rest)")
					end
				end
				continue
			end

			if ch.skinned then
				-- Comes with its mesh through Export Deform + Append deform mesh
				table.insert(result.skippedSkinned, ch.name)
				continue
			end

			local parentInst = self:_findChannel(ch.parent, created)
			if not parentInst then
				table.insert(result.failed, ch.name .. " (parent '" .. tostring(ch.parent) .. "' not in rig)")
				continue
			end

			if ch.kind == "Bone" or parentInst:IsA("Bone") then
				if not (parentInst:IsA("BasePart") or parentInst:IsA("Bone")) then
					table.insert(result.failed, ch.name .. " (Bones need a part or bone parent)")
					continue
				end
				local bone = Instance.new("Bone")
				bone.Name = ch.name
				bone.CFrame = rel
				bone.Parent = parentInst
				created[ch.name] = bone
				table.insert(result.created, ch.name)
				table.insert(applied, { name = ch.name, blender_name = ch.blender_name, kind = "Bone" })
			else
				local parentPart = parentInst :: BasePart
				local part = Instance.new("Part")
				part.Name = ch.name
				part.Size = Vector3.new(0.2, 0.2, 0.2)
				part.Transparency = 1
				part.CanCollide = false
				part.CanQuery = false
				part.CanTouch = false
				part.CastShadow = false
				part.Massless = true
				part.Anchored = false
				part.CFrame = parentPart.CFrame * rel
				part:SetAttribute("BBrbxHandle", true)
				local motor = Instance.new("Motor6D")
				motor.Name = ch.name
				motor.Part0 = parentPart
				motor.Part1 = part
				motor.C0 = rel
				motor.C1 = CFrame.identity
				motor.Parent = part
				part.Parent = parentPart.Parent
				created[ch.name] = part
				table.insert(result.created, ch.name)
				table.insert(applied, { name = ch.name, blender_name = ch.blender_name, kind = "Motor6D" })
			end
		end
	end)
	if recording then
		ChangeHistoryService:FinishRecording(
			recording,
			if okApply then Enum.FinishRecordingOperation.Commit else Enum.FinishRecordingOperation.Cancel
		)
	end
	if not okApply then
		return summary(false, "Synchronise failed: " .. tostring(applyErr))
	end

	-- Rebuild the rig so the new channels exist, then let Blender stamp its bones
	-- (from the Blender rest for new ones, and from the fresh Studio rest for the rest).
	sync:invalidateRestCalibration()
	self.rigManager:setRig(rigModel)
	local restData = sync:buildRestCalibration(State.activeRig)
	local okStamp, _, stampErr = connection:BBRequest(port, "POST", "/bb/rig_applied", { armature = armature }, {
		applied = applied,
		rescaled = rescaled,
		target_bone_rest = restData,
	})

	local parts = {}
	for _, note in ipairs(scaledNotes) do
		table.insert(parts, note)
	end
	if #result.created > 0 then
		table.insert(parts, string.format("created %d", #result.created))
	end
	if #result.updated > 0 then
		table.insert(parts, string.format("updated %d", #result.updated))
	end
	if #result.skippedSkinned > 0 then
		table.insert(parts, string.format("%d skinned (use Export Deform)", #result.skippedSkinned))
	end
	if #result.failed > 0 then
		table.insert(parts, string.format("%d failed", #result.failed))
	end
	if #parts == 0 then
		table.insert(parts, "rig already matches Blender")
	end
	if not okStamp then
		table.insert(parts, "Blender stamping failed: " .. tostring(stampErr))
		result.ok = false
	end
	if layout.warnings and #layout.warnings > 0 then
		table.insert(parts, "warnings: " .. table.concat(layout.warnings, "; "))
	end
	result.message = "Synchronise: " .. table.concat(parts, ", ")
	for _, f in ipairs(result.failed) do
		warn("[BBrbx] Synchronise: " .. f)
	end
	print("[BBrbx] " .. result.message)
	return result
end

return RigPushService
