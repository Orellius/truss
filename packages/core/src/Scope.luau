--!strict

-- Ownership container that disposes registered resources in LIFO order.
-- Supports functions, threads, RBXScriptConnections, Instances, child Scopes,
-- and tables implementing clean / Disconnect / disconnect / Destroy / destroy.

local Runtime = require("./Runtime")

type ScopeFields = {
	_dead: boolean,
	_items: { unknown },
}

local DISPOSE_METHODS: { string } = table.freeze({
	"clean",
	"Disconnect",
	"disconnect",
	"Destroy",
	"destroy",
})

-- Reads a property through a helper function so `pcall` can safely probe
-- guarded tables whose `__index` throws on unknown keys (such as Net handles)
-- while still resolving metatable-inherited cleanup methods.
local function readMethod(target: { [string]: unknown }, methodName: string): unknown
	return target[methodName]
end

local function dispose(item: unknown)
	local primitiveKind = type(item)
	local rbxKind = typeof(item)

	if primitiveKind == "function" then
		local cleanup = item :: () -> ()
		cleanup()
		return
	end

	if primitiveKind == "thread" then
		Runtime.cancelThread(item :: thread)
		return
	end

	if rbxKind == "RBXScriptConnection" then
		(item :: RBXScriptConnection):Disconnect()
		return
	end

	if rbxKind == "Instance" then
		(item :: Instance):Destroy()
		return
	end

	if primitiveKind == "table" then
		local tableItem = item :: { [string]: unknown }
		for _, methodName in DISPOSE_METHODS do
			local ok, candidate = pcall(readMethod, tableItem, methodName)
			if ok and type(candidate) == "function" then
				local method = candidate :: (unknown) -> ()
				method(tableItem)
				return
			end
		end
		error("Scope: table lacks clean/Disconnect/Destroy", 3)
	end

	error(`Scope: unsupported disposable '{rbxKind}'`, 3)
end

local Scope = {}
Scope.__index = Scope

export type Scope = typeof(setmetatable({} :: ScopeFields, Scope))

-- Creates a new empty Scope.
function Scope.new(): Scope
	return setmetatable({
		_dead = false,
		_items = {} :: { unknown },
	}, Scope)
end

-- Registers `item` for cleanup and returns it.
-- If the scope has already been cleaned, `item` is disposed immediately.
function Scope.add<T>(self: Scope, item: T): T
	if item == nil then
		return item :: T
	end
	if self._dead then
		dispose(item)
	else
		table.insert(self._items, item)
	end
	return item :: T
end

-- Disposes all registered items in reverse insertion order (LIFO).
-- Calling `clean` more than once is a no-op. If one or more items throw,
-- remaining items are still cleaned before the first error is rethrown.
function Scope.clean(self: Scope)
	if self._dead then
		return
	end
	self._dead = true

	local items = self._items
	local firstError: unknown = nil

	for index = #items, 1, -1 do
		local item = items[index]
		items[index] = nil
		local ok, err = pcall(dispose, item)
		if not ok and firstError == nil then
			firstError = err
		end
	end

	if firstError ~= nil then
		error(tostring(firstError), 2)
	end
end

-- Returns `true` once `clean()` has started, and `false` beforehand.
function Scope.isDead(self: Scope): boolean
	return self._dead
end

return table.freeze(Scope)
