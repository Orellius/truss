--!strict

-- Rollback-aware, deduplicated effect scheduler for Server Authority.
-- Simulation steps stage effects via `emit(key, simTime, play, undo?)`.
-- `onRollback(rollbackTime)` discards unplayed entries newer than `rollbackTime`
-- and marks already-played entries unconfirmed without immediately undoing them.
-- If resimulation re-emits the same `key`, it is re-confirmed with zero
-- double-fire or flicker; otherwise `flush()` (called in `PreRender`) invokes
-- `undo` once for unconfirmed active entries and `play` once for new entries.

export type EffectUndo = () -> ()
export type EffectPlay = (() -> EffectUndo?) | (() -> ())

export type EffectOptions = {
	read historyWindow: number?,
	read epsilon: number?,
	read onError: ((message: string) -> ())?,
}

type QueuedEffect = {
	read key: string,
	time: number,
	play: EffectPlay,
	undo: EffectUndo?,
}

type ActiveEffect = {
	read key: string,
	time: number,
	confirmed: boolean,
	undo: EffectUndo?,
}

local DEFAULT_HISTORY_WINDOW = 2.0
local DEFAULT_EPSILON = 1e-4

local function defaultOnError(message: string)
	warn(message)
end

local function isFinite(value: unknown): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function isFiniteNonNegative(value: unknown): boolean
	return isFinite(value) and (value :: number) >= 0
end

local function runUndo(onError: (message: string) -> (), key: string, undoFn: EffectUndo?)
	if undoFn == nil then
		return
	end
	local ok, err = pcall(undoFn)
	if not ok then
		onError(`Effects: undo failed for '{key}': {err}`)
	end
end

type EffectsFields = {
	_historyWindow: number,
	_epsilon: number,
	_onError: (message: string) -> (),
	_dead: boolean,
	_flushCutoff: number?,
	_queued: { QueuedEffect },
	_queuedByKey: { [string]: QueuedEffect },
	_active: { [string]: ActiveEffect },
}

local Effects = {}
Effects.__index = Effects

export type Effects = typeof(setmetatable({} :: EffectsFields, Effects))

-- Creates a new Effects scheduler.
function Effects.new(options: EffectOptions?): Effects
	local config: EffectOptions = options or {}
	local historyWindow = if config.historyWindow ~= nil then config.historyWindow else DEFAULT_HISTORY_WINDOW
	local epsilon = if config.epsilon ~= nil then config.epsilon else DEFAULT_EPSILON
	assert(isFiniteNonNegative(historyWindow), "Effects: historyWindow must be finite >= 0")
	assert(isFiniteNonNegative(epsilon), "Effects: epsilon must be finite >= 0")

	return setmetatable({
		_historyWindow = historyWindow,
		_epsilon = epsilon,
		_onError = config.onError or defaultOnError,
		_dead = false,
		_flushCutoff = nil :: number?,
		_queued = {} :: { QueuedEffect },
		_queuedByKey = {} :: { [string]: QueuedEffect },
		_active = {} :: { [string]: ActiveEffect },
	}, Effects)
end

-- Stages an effect for execution on the next `flush()`. If `key` was already
-- played and not yet pruned, re-confirms it without re-running `play`.
function Effects.emit(self: Effects, key: string, simTime: number, play: EffectPlay, undo: EffectUndo?)
	if self._dead then
		return
	end
	assert(type(key) == "string" and #key > 0, "Effects.emit: key must be a non-empty string")
	assert(isFinite(simTime), "Effects.emit: simTime must be a finite number")
	assert(type(play) == "function", "Effects.emit: play must be a function")

	local active = self._active[key]
	if active ~= nil then
		if not active.confirmed then
			active.confirmed = true
			active.time = simTime
			if undo ~= nil then
				active.undo = undo
			end
		end
		return
	end

	local existing = self._queuedByKey[key]
	if existing ~= nil then
		if simTime < existing.time then
			existing.time = simTime
			existing.play = play
			existing.undo = undo
		end
		return
	end

	local entry: QueuedEffect = {
		key = key,
		time = simTime,
		play = play,
		undo = undo,
	}
	table.insert(self._queued, entry)
	self._queuedByKey[key] = entry
end

-- Drops unplayed entries newer than `rollbackTime + epsilon` and marks played
-- active entries newer than `rollbackTime + epsilon` as awaiting re-confirmation.
function Effects.onRollback(self: Effects, rollbackTime: number)
	if self._dead then
		return
	end
	assert(isFinite(rollbackTime), "Effects.onRollback: rollbackTime must be a finite number")
	local cutoff = rollbackTime + self._epsilon
	if self._flushCutoff ~= nil and cutoff < self._flushCutoff then
		self._flushCutoff = cutoff
	end
	local queued = self._queued
	for index = #queued, 1, -1 do
		local entry = queued[index]
		if entry.time > cutoff then
			table.remove(queued, index)
			self._queuedByKey[entry.key] = nil
		end
	end

	for _, active in self._active do
		if active.time > cutoff then
			active.confirmed = false
		end
	end
end

-- Undoes mispredicted (unconfirmed) active effects, plays newly queued effects
-- in FIFO order, and prunes confirmed history older than `historyWindow`.
function Effects.flush(self: Effects, currentSimTime: number?)
	if self._dead then
		return
	end
	assert(currentSimTime == nil or isFinite(currentSimTime), "Effects.flush: currentSimTime must be finite")

	local toUndo: { ActiveEffect } = {}
	for _, active in self._active do
		if not active.confirmed then
			table.insert(toUndo, active)
		end
	end
	for _, active in toUndo do
		if self._dead then
			return
		end
		if self._active[active.key] ~= active or active.confirmed then
			continue
		end
		self._active[active.key] = nil
		runUndo(self._onError, active.key, active.undo)
	end

	local batch = table.clone(self._queued)
	table.clear(self._queued)
	table.clear(self._queuedByKey)

	local prevCutoff = self._flushCutoff
	self._flushCutoff = math.huge
	for _, entry in batch do
		if self._dead then
			break
		end
		if entry.time > (self._flushCutoff :: number) or self._active[entry.key] ~= nil then
			continue
		end
		local ok, result = pcall(entry.play)
		if not ok then
			self._onError(`Effects: play failed for '{entry.key}': {result}`)
			continue
		end
		local undoFn: EffectUndo? = if entry.undo ~= nil
			then entry.undo
			elseif type(result) == "function" then result :: EffectUndo
			else nil
		if self._dead then
			runUndo(self._onError, entry.key, undoFn)
			break
		end
		self._active[entry.key] = {
			key = entry.key,
			time = entry.time,
			confirmed = entry.time <= (self._flushCutoff :: number),
			undo = undoFn,
		}
	end
	local flushCutoff = self._flushCutoff :: number
	self._flushCutoff = if prevCutoff ~= nil then math.min(prevCutoff, flushCutoff) else nil

	if not self._dead and currentSimTime ~= nil then
		local expireBefore = currentSimTime - self._historyWindow
		for key, active in self._active do
			if active.confirmed and active.time < expireBefore then
				self._active[key] = nil
			end
		end
	end
end

-- Returns the number of currently tracked active (played) effects.
function Effects.activeCount(self: Effects): number
	local count = 0
	for _ in self._active do
		count += 1
	end
	return count
end

-- Returns the number of queued effects awaiting the next `flush()`.
function Effects.queuedCount(self: Effects): number
	return #self._queued
end

-- Undoes all active effects, clears the queue, and marks the scheduler dead.
function Effects.destroy(self: Effects)
	if self._dead then
		return
	end
	self._dead = true
	table.clear(self._queued)
	table.clear(self._queuedByKey)

	local remaining = table.clone(self._active)
	table.clear(self._active)
	for _, active in remaining do
		runUndo(self._onError, active.key, active.undo)
	end
end

return table.freeze(Effects)
