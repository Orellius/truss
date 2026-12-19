--!strict

-- Minimal reactive value cell without derived graphs or hidden subscriptions.
-- Notifications are skipped when the new value equals the current value (`==`).

local Runtime = require("./Runtime")

type ListenerEntry<T> = {
	callback: (nextValue: T, previousValue: T) -> (),
	active: boolean,
}

type AtomFields<T> = {
	_value: T,
	_listeners: { ListenerEntry<T> },
}

local Atom = {}
Atom.__index = Atom

export type Atom<T> = typeof(setmetatable({} :: AtomFields<T>, Atom))

-- Creates a new Atom initialized to `initialValue`.
function Atom.new<T>(initialValue: T): Atom<T>
	return setmetatable({
		_value = initialValue,
		_listeners = {} :: { ListenerEntry<T> },
	}, Atom)
end

-- Returns the current stored value.
function Atom.get<T>(self: Atom<T>): T
	return self._value
end

-- Replaces the stored value and notifies active subscribers when it changed.
function Atom.set<T>(self: Atom<T>, nextValue: T)
	local previousValue = self._value
	if nextValue == previousValue then
		return
	end
	self._value = nextValue

	for _, entry in table.clone(self._listeners) do
		if entry.active then
			entry.callback(nextValue, previousValue)
		end
	end
end

-- Computes the next value from the current one, applies it, and returns it.
function Atom.update<T>(self: Atom<T>, updater: (current: T) -> T): T
	self:set(updater(self._value))
	return self._value
end

-- Subscribes to changes and returns an idempotent unsubscribe function.
function Atom.subscribe<T>(self: Atom<T>, callback: (nextValue: T, previousValue: T) -> ()): () -> ()
	local entry: ListenerEntry<T> = {
		callback = callback,
		active = true,
	}
	table.insert(self._listeners, entry)

	return function()
		if not entry.active then
			return
		end
		entry.active = false
		Runtime.removeValue(self._listeners, entry)
	end
end

return table.freeze(Atom)
