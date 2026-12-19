--!strict

-- Deterministic manual clock for testing timeouts, rate limits, and shutdowns.

type Timer = {
	due: number,
	id: number,
	callback: () -> (),
	active: boolean,
}

type FakeClockFields = {
	_current: number,
	_nextId: number,
	_timers: { Timer },
	read now: () -> number,
	read after: (delaySeconds: number, callback: () -> ()) -> () -> (),
}

local FakeClock = {}
FakeClock.__index = FakeClock

export type FakeClock = typeof(setmetatable({} :: FakeClockFields, FakeClock))

-- Creates a new FakeClock starting at `initialTime` (default `0`).
function FakeClock.new(initialTime: number?): FakeClock
	local self: FakeClock
	self = setmetatable({
		_current = initialTime or 0,
		_nextId = 0,
		_timers = {} :: { Timer },
		now = function(): number
			return self._current
		end,
		after = function(delaySeconds: number, callback: () -> ()): () -> ()
			self._nextId += 1
			local timer: Timer = {
				due = self._current + math.max(0, delaySeconds),
				id = self._nextId,
				callback = callback,
				active = true,
			}
			table.insert(self._timers, timer)
			return function()
				timer.active = false
			end
		end,
	}, FakeClock)
	return self
end

-- Advances the clock by `deltaSeconds`, executing due timers in deterministic
-- `(due, id)` order.
function FakeClock.advance(self: FakeClock, deltaSeconds: number)
	local target = self._current + math.max(0, deltaSeconds)
	local timers = self._timers

	while true do
		local bestIndex: number? = nil
		local bestTimer: Timer? = nil

		for index = #timers, 1, -1 do
			local timer = timers[index]
			if not timer.active then
				table.remove(timers, index)
				if bestIndex ~= nil then
					bestIndex -= 1
				end
			elseif timer.due <= target then
				local isEarlier = bestTimer == nil
					or timer.due < bestTimer.due
					or (timer.due == bestTimer.due and timer.id < bestTimer.id)
				if isEarlier then
					bestIndex = index
					bestTimer = timer
				end
			end
		end

		if bestIndex == nil then
			break
		end

		local due = table.remove(timers, bestIndex) :: Timer
		due.active = false
		self._current = due.due
		due.callback()
	end

	self._current = target
end

return table.freeze(FakeClock)
