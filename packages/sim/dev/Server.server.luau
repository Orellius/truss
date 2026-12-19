--!strict

local TrussSim = require("@truss-sim")
local State = TrussSim.State
local Sim = TrussSim.Sim

local DummyState = State.define({
	hp = State.uint(12, 100),
	dashing = State.bool(false),
	energy = State.fixed(16, 100, 10),
	tag = State.string(16, "idle"),
	pos = State.vec3(),
})

local dummy = workspace:WaitForChild("SimDummy") :: Part
DummyState.init(dummy)

local sim = Sim.new()
local tickCount = 0
local despawnSpawned = 0

sim:step(function()
	tickCount += 1
	script:SetAttribute("TickCount", tickCount)

	if script:GetAttribute("TriggerDiverge") == true then
		script:SetAttribute("TriggerDiverge", false)
		DummyState.write(dummy, {
			hp = 42,
			dashing = false,
			energy = 3.5,
			tag = "auth",
			pos = Vector3.new(10, 2, -5),
		})
	end

	if script:GetAttribute("TriggerDespawn") == true then
		script:SetAttribute("TriggerDespawn", false)
		local temp = Instance.new("Part")
		temp.Name = "SimDevTempDespawn"
		temp.Anchored = true
		temp.Parent = workspace
		sim:despawn(temp)
		despawnSpawned += 1
		script:SetAttribute("DespawnSpawned", despawnSpawned)
	end
end, Enum.StepFrequency.Hz60, 0)

script:SetAttribute("Ready", true)
