--!strict

-- Fixed-step Server Authority loop coordinator built around verified Roblox
-- engine behavior (Studio 0.751.0.7511587):
--   - `Workspace.DistributedGameTime` stays frozen during resimulation, so
--     `Sim` maintains its own rollback-safe `simTime` clock (reset on
--     `Rollback(time)` and incremented by `dt` at `Hz60` priority `-1000000`).
--   - `RunService:IsResimulating()` is `false` inside `Rollback` and `true`
--     during replayed `BindToSimulation` and `PostSimulation` calls.
--   - `Instance:Destroy()` throws inside `BindToSimulation` and is silently
--     allowed inside `PostSimulation` even while `IsResimulating() == true`, so
--     `Sim:despawn()` cancels queued entries newer than `rollbackTime` and only
--     flushes `Destroy()` in `PostSimulation` when `IsResimulating() == false`.

local Effects = require("./Effects")
local Scope = require("@truss/Scope")

export type ConnectionLike = {
	read Disconnect: (self: ConnectionLike) -> (),
}

export type Connection = RBXScriptConnection | ConnectionLike

export type SignalLike<Args...> = {
	read Connect: (self: SignalLike<Args...>, callback: (Args...) -> ()) -> ConnectionLike,
}

export type Destroyable = Instance | {
	read Destroy: (self: Destroyable) -> (),
}

export type MockRunServiceLike = {
	read Rollback: SignalLike<number>,
	read PostSimulation: SignalLike<number>,
	read PreRender: SignalLike<number>?,
	read BindToSimulation: (
		self: MockRunServiceLike,
		callback: (dt: number) -> (),
		frequency: Enum.StepFrequency?,
		priority: number?
	) -> ConnectionLike,
	read IsResimulating: (self: MockRunServiceLike) -> boolean,
	read IsClient: (self: MockRunServiceLike) -> boolean,
	read SetPredictionMode: ((self: MockRunServiceLike, context: Instance, mode: Enum.PredictionMode) -> ())?,
}

export type RunServiceLike = RunService | MockRunServiceLike

export type SimStepCallback = (dt: number, simTime: number, isResimulating: boolean) -> ()
export type RollbackCallback = (rollbackTime: number) -> ()

export type SimOptions = {
	read runService: RunServiceLike?,
	read initialTime: number?,
	read epsilon: number?,
	read effectHistoryWindow: number?,
	read onError: ((message: string) -> ())?,
}

type DespawnEntry = {
	read target: Destroyable,
	time: number,
}

type RollbackEntry = {
	read callback: RollbackCallback,
	active: boolean,
}

local DEFAULT_EPSILON = 1e-4
local CLOCK_PRIORITY = -1000000

local function defaultOnError(message: string)
	warn(message)
end

local function noop() end

local function isFinite(value: unknown): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function isResimulating(rs: RunServiceLike): boolean
	if typeof(rs) == "Instance" then
		return (rs :: RunService):IsResimulating()
	end
	return (rs :: MockRunServiceLike):IsResimulating()
end

local function isClient(rs: RunServiceLike): boolean
	if typeof(rs) == "Instance" then
		return (rs :: RunService):IsClient()
	end
	return (rs :: MockRunServiceLike):IsClient()
end

local function bindToSim(
	rs: RunServiceLike,
	callback: (dt: number) -> (),
	frequency: Enum.StepFrequency?,
	priority: number?
): Connection
	if typeof(rs) == "Instance" then
		return (rs :: RunService):BindToSimulation(callback, frequency, priority)
	end
	return (rs :: MockRunServiceLike):BindToSimulation(callback, frequency, priority)
end

local function disconnectRaw(connection: Connection)
	if typeof(connection) == "RBXScriptConnection" then
		(connection :: RBXScriptConnection):Disconnect()
		return
	end
	(connection :: ConnectionLike):Disconnect()
end

local function destroyTarget(target: Destroyable)
	if typeof(target) == "Instance" then
		(target :: Instance):Destroy()
		return
	end
	target:Destroy()
end

type SimFields = {
	read scope: Scope.Scope,
	read effects: Effects.Effects,
	_runService: RunServiceLike,
	_isClient: boolean,
	_simTime: number,
	_epsilon: number,
	_onError: (message: string) -> (),
	_despawns: { [Destroyable]: DespawnEntry },
	_rollbackHooks: { RollbackEntry },
	_steps: { [ConnectionLike]: true },
}

local Sim = {}
Sim.__index = Sim

export type Sim = typeof(setmetatable({} :: SimFields, Sim))

-- Creates a new Sim coordinator bound to `RunService` (or a mock).
function Sim.new(options: SimOptions?): Sim
	local config: SimOptions = options or {}
	local runService = config.runService
	if runService == nil then
		assert(type(game) ~= "nil", "Sim: runService option required outside Roblox")
		runService = game:GetService("RunService")
	end
	local rs = runService :: RunServiceLike

	local epsilon = if config.epsilon ~= nil then config.epsilon else DEFAULT_EPSILON
	assert(isFinite(epsilon) and epsilon >= 0, "Sim: epsilon must be finite >= 0")

	local initialTime = if config.initialTime ~= nil
		then config.initialTime
		elseif type(workspace) ~= "nil" then workspace.DistributedGameTime
		else 0
	assert(isFinite(initialTime), "Sim: initialTime must be finite")

	local onError = config.onError or defaultOnError
	local scope = Scope.new()
	local effects = scope:add(Effects.new({
		historyWindow = config.effectHistoryWindow,
		epsilon = epsilon,
		onError = onError,
	}))

	local self = setmetatable({
		scope = scope,
		effects = effects,
		_runService = rs,
		_isClient = isClient(rs),
		_simTime = initialTime,
		_epsilon = epsilon,
		_onError = onError,
		_despawns = {} :: { [Destroyable]: DespawnEntry },
		_rollbackHooks = {} :: { RollbackEntry },
		_steps = {} :: { [ConnectionLike]: true },
	}, Sim)

	scope:add(function()
		for handle in table.clone(self._steps) do
			pcall(handle.Disconnect, handle)
		end
		table.clear(self._steps)
	end)

	local function onRollback(rollbackTime: number)
		if self.scope:isDead() then
			return
		end
		assert(isFinite(rollbackTime), "Sim: rollbackTime must be finite")
		self._simTime = rollbackTime
		local cutoff = rollbackTime + self._epsilon
		for target, entry in self._despawns do
			if entry.time > cutoff then
				self._despawns[target] = nil
			end
		end
		self.effects:onRollback(rollbackTime)
		for _, hook in table.clone(self._rollbackHooks) do
			if hook.active and not self.scope:isDead() then
				local ok, err = pcall(hook.callback, rollbackTime)
				if not ok then
					self._onError(`Sim: rollback callback failed: {err}`)
				end
			end
		end
	end

	local function onPostSimulation()
		if self.scope:isDead() or isResimulating(self._runService) or next(self._despawns) == nil then
			return
		end
		local batch = table.clone(self._despawns)
		table.clear(self._despawns)
		for target in batch do
			if self.scope:isDead() then
				return
			end
			local ok, err = pcall(destroyTarget, target)
			if not ok then
				self._onError(`Sim: deferred destroy failed: {err}`)
			end
		end
	end

	local ok, err = pcall(function()
		local hz60 = if type(Enum) ~= "nil" then Enum.StepFrequency.Hz60 else nil
		scope:add(bindToSim(rs, function(dt: number)
			self._simTime += dt
		end, hz60, CLOCK_PRIORITY))
		if typeof(rs) == "Instance" then
			local service = rs :: RunService
			scope:add(service.Rollback:Connect(onRollback))
			scope:add(service.PostSimulation:Connect(onPostSimulation))
			if self._isClient then
				scope:add(service.PreRender:Connect(function()
					self.effects:flush(self._simTime)
				end))
			end
			return
		end
		local mock = rs :: MockRunServiceLike
		scope:add(mock.Rollback:Connect(onRollback))
		scope:add(mock.PostSimulation:Connect(onPostSimulation))
		if self._isClient and mock.PreRender ~= nil then
			scope:add(mock.PreRender:Connect(function()
				self.effects:flush(self._simTime)
			end))
		end
	end)
	if not ok then
		pcall(scope.clean, scope)
		error(err, 2)
	end

	return self
end

-- Returns the current rollback-safe simulation time (in seconds).
function Sim.time(self: Sim): number
	return self._simTime
end

-- Returns `true` while the engine is replaying rolled-back simulation steps.
function Sim.isResimulating(self: Sim): boolean
	return isResimulating(self._runService)
end

-- Binds a fixed-step callback receiving `(dt, simTime, isResimulating)`.
function Sim.step(
	self: Sim,
	callback: SimStepCallback,
	frequency: Enum.StepFrequency?,
	priority: number?
): ConnectionLike
	assert(not self.scope:isDead(), "Sim: cannot bind step on destroyed Sim")
	assert(
		priority == nil or priority > CLOCK_PRIORITY,
		`Sim: step priority must be > {CLOCK_PRIORITY} (reserved for sim clock)`
	)
	local raw: Connection? = bindToSim(self._runService, function(dt: number)
		callback(dt, self._simTime, isResimulating(self._runService))
	end, frequency, priority)
	local handle: ConnectionLike
	handle = table.freeze({
		Disconnect = function(_self: ConnectionLike)
			local conn = raw
			if conn == nil then
				return
			end
			raw = nil
			self._steps[handle] = nil
			disconnectRaw(conn)
		end,
	})
	self._steps[handle] = true
	return handle
end

-- Registers a callback invoked after `simTime`, despawns, and effects rewind
-- on `RunService.Rollback`. Returns an idempotent unsubscribe function.
function Sim.onRollback(self: Sim, callback: RollbackCallback): () -> ()
	if self.scope:isDead() then
		return noop
	end
	local entry: RollbackEntry = { callback = callback, active = true }
	table.insert(self._rollbackHooks, entry)
	return function()
		if not entry.active then
			return
		end
		entry.active = false
		local index = table.find(self._rollbackHooks, entry)
		if index ~= nil then
			table.remove(self._rollbackHooks, index)
		end
	end
end

-- Enables (or changes) client-side prediction mode for `context`.
function Sim.predict(self: Sim, context: Instance, mode: Enum.PredictionMode?)
	local targetMode = if mode ~= nil then mode elseif type(Enum) ~= "nil" then Enum.PredictionMode.On else nil
	assert(targetMode ~= nil, "Sim.predict: mode required outside Roblox")
	local rs = self._runService
	if typeof(rs) == "Instance" then
		(rs :: RunService):SetPredictionMode(context, targetMode)
		return
	end
	local mock = rs :: MockRunServiceLike
	if mock.SetPredictionMode ~= nil then
		mock:SetPredictionMode(context, targetMode)
	end
end

-- Stages `target` for `Destroy()` on the next non-resimulated `PostSimulation`.
-- Safe to call inside `BindToSimulation` and cancelled automatically if a
-- rollback rewinds past the tick that requested the despawn before that flush.
-- For client-predicted destruction that may be rolled back across network RTT,
-- hide the visual via `emitEffect` with an `undo` callback and call `despawn`
-- on the authoritative server instead.
function Sim.despawn(self: Sim, target: Destroyable)
	if self.scope:isDead() then
		return
	end
	local existing = self._despawns[target]
	if existing ~= nil then
		existing.time = math.min(existing.time, self._simTime)
		return
	end
	self._despawns[target] = {
		target = target,
		time = self._simTime,
	}
end

-- Returns the number of instances currently queued for deferred destruction.
function Sim.pendingDespawns(self: Sim): number
	local count = 0
	for _ in self._despawns do
		count += 1
	end
	return count
end

-- Convenience wrapper staging an effect stamped with the current `simTime`.
-- No-op on the server (where `PreRender` is not bound) so shared simulation
-- steps never accumulate unflushed effects; drive `sim.effects` directly for
-- manual headless flushing.
function Sim.emitEffect(self: Sim, key: string, play: Effects.EffectPlay, undo: Effects.EffectUndo?)
	if not self._isClient then
		return
	end
	self.effects:emit(key, self._simTime, play, undo)
end

-- Disconnects all owned signals, clears pending despawns, and destroys `effects`.
function Sim.destroy(self: Sim)
	if self.scope:isDead() then
		return
	end
	table.clear(self._despawns)
	table.clear(self._rollbackHooks)
	self.scope:clean()
end

return table.freeze(Sim)
