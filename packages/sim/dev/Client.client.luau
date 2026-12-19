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
local sim = Sim.new()
sim:predict(dummy)

local rollbacks = 0
local resimSteps = 0
local lastSimTime = -1
local lastRollbackTime = -1
local dashPlays = 0
local dashUndos = 0
local confirmPlays = 0
local confirmUndos = 0
local clockErrors = 0
local dgtFrozenSeen = 0
local lastDgt = -1

sim:onRollback(function(rollbackTime: number)
	rollbacks += 1
	lastRollbackTime = rollbackTime
	lastSimTime = rollbackTime
	lastDgt = workspace.DistributedGameTime
	script:SetAttribute("Rollbacks", rollbacks)
	script:SetAttribute("LastRollbackTime", rollbackTime)
end)

sim:step(function(dt: number, simTime: number, isResimulating: boolean)
	if lastSimTime >= 0 and math.abs((simTime - lastSimTime) - dt) > 1e-3 then
		clockErrors += 1
		script:SetAttribute("ClockErrors", clockErrors)
	end
	lastSimTime = simTime

	if isResimulating then
		resimSteps += 1
		if math.abs(workspace.DistributedGameTime - lastDgt) < 1e-6 then
			dgtFrozenSeen += 1
		end
		script:SetAttribute("ResimSteps", resimSteps)
		script:SetAttribute("DgtFrozenSeen", dgtFrozenSeen)
	end

	-- Predict a dash only when input is requested AND server has not overridden tag to "auth".
	local snap = DummyState.read(dummy)
	local dashId = script:GetAttribute("PredictDashId")
	if type(dashId) == "number" and dashId > 0 and snap.tag ~= "auth" then
		DummyState.write(dummy, { dashing = true, energy = 5.0 })
		sim:emitEffect(`dash_{dashId}`, function()
			dashPlays += 1
			script:SetAttribute("DashPlays", dashPlays)
		end, function()
			dashUndos += 1
			script:SetAttribute("DashUndos", dashUndos)
		end)
	end

	-- Confirmed effect: re-emits unconditionally even after server rollback.
	local confirmId = script:GetAttribute("ConfirmFxId")
	if type(confirmId) == "number" and confirmId > 0 then
		sim:emitEffect(`confirm_{confirmId}`, function()
			confirmPlays += 1
			script:SetAttribute("ConfirmPlays", confirmPlays)
		end, function()
			confirmUndos += 1
			script:SetAttribute("ConfirmUndos", confirmUndos)
		end)
	end
end, Enum.StepFrequency.Hz60, 0)

script:SetAttribute("Ready", true)
script:SetAttribute("Rollbacks", 0)
script:SetAttribute("DashPlays", 0)
script:SetAttribute("DashUndos", 0)
script:SetAttribute("ConfirmPlays", 0)
script:SetAttribute("ConfirmUndos", 0)
script:SetAttribute("ClockErrors", 0)
script:SetAttribute("DgtFrozenSeen", 0)
script:SetAttribute("LastRollbackTime", lastRollbackTime)
