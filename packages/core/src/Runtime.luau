--!strict

-- Internal runtime helpers shared across truss core modules.
-- Not exported from `packages/core/src/init.luau`. Supports both Roblox (where
-- `task` and `game` are present) and headless Lune (where both are `nil`).

export type AfterFn = (delaySeconds: number, callback: () -> ()) -> () -> ()
export type ErrorHandler = (message: string) -> ()

export type EventLike<Args...> = {
	read Connect: (self: EventLike<Args...>, callback: (Args...) -> ()) -> unknown,
}

export type MockPlayersLike = {
	read PlayerAdded: EventLike<Player>,
	read PlayerRemoving: EventLike<Player>,
	read GetPlayers: (self: MockPlayersLike) -> { Player },
}

export type PlayersLike = Players | MockPlayersLike

local hasTask = type(task) == "table"
local hasGame = type(game) ~= "nil"
local U32_MAX = 4294967295

local Runtime = {}

Runtime.hasTask = hasTask
Runtime.hasGame = hasGame
Runtime.U32_MAX = U32_MAX
Runtime.U32_MOD = 4294967296
Runtime.U32_HALF = 2147483648

function Runtime.noop() end

function Runtime.warnError(message: string)
	warn(message)
end

function Runtime.callOptional(callback: (() -> ())?)
	if callback ~= nil then
		callback()
	end
end

function Runtime.isFiniteNumber(value: unknown): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

function Runtime.isFiniteNonNegative(value: unknown): boolean
	return type(value) == "number" and value == value and value >= 0 and value < math.huge
end

function Runtime.isU32(value: unknown): boolean
	return type(value) == "number" and value >= 0 and value <= U32_MAX and value % 1 == 0
end

function Runtime.removeValue<T>(list: { T }, value: T)
	local index = table.find(list, value)
	if index ~= nil then
		table.remove(list, index)
	end
end

function Runtime.cancelThread(thread: thread)
	if coroutine.status(thread) ~= "suspended" then
		return
	end
	if hasTask then
		task.cancel(thread)
	else
		coroutine.close(thread)
	end
end

function Runtime.resumeThread<Args...>(thread: thread, onError: ErrorHandler?, ...: Args...)
	if coroutine.status(thread) ~= "suspended" then
		return
	end
	if hasTask then
		task.spawn(thread, ...)
		return
	end
	local ok, err = coroutine.resume(thread, ...)
	if not ok then
		local handler = onError or Runtime.warnError
		handler(debug.traceback(thread, tostring(err)))
	end
end

function Runtime.spawnThread(fn: () -> (), onError: ErrorHandler?): thread?
	local thread = coroutine.create(function()
		local ok, err = pcall(fn)
		if not ok then
			local handler = onError or Runtime.warnError
			handler(tostring(err))
		end
	end)
	Runtime.resumeThread(thread, onError)
	if coroutine.status(thread) ~= "dead" then
		return thread
	end
	return nil
end

function Runtime.scheduleAfter(delaySeconds: number, callback: () -> ()): () -> ()
	if not hasTask then
		return Runtime.noop
	end
	local thread = task.delay(delaySeconds, callback)
	return function()
		Runtime.cancelThread(thread)
	end
end

function Runtime.getPlayersService(): Players?
	if not hasGame then
		return nil
	end
	return game:GetService("Players")
end

function Runtime.getPlayers(players: PlayersLike): { Player }
	if typeof(players) == "Instance" and players:IsA("Players") then
		local service: Players = players
		return service:GetPlayers()
	end
	local mock = players :: MockPlayersLike
	return mock:GetPlayers()
end

function Runtime.onPlayerAdded(players: PlayersLike, callback: (player: Player) -> ()): unknown
	if typeof(players) == "Instance" and players:IsA("Players") then
		local service: Players = players
		return service.PlayerAdded:Connect(callback)
	end
	local mock = players :: MockPlayersLike
	return mock.PlayerAdded:Connect(callback)
end

function Runtime.onPlayerRemoving(players: PlayersLike, callback: (player: Player) -> ()): unknown
	if typeof(players) == "Instance" and players:IsA("Players") then
		local service: Players = players
		return service.PlayerRemoving:Connect(function(player: Player)
			callback(player)
		end)
	end
	local mock = players :: MockPlayersLike
	return mock.PlayerRemoving:Connect(callback)
end

function Runtime.getReplicatedStorage(): ReplicatedStorage?
	if not hasGame then
		return nil
	end
	return game:GetService("ReplicatedStorage")
end

function Runtime.isStudio(): boolean
	if not hasGame then
		return false
	end
	local ok, result = pcall(function()
		return game:GetService("RunService"):IsStudio()
	end)
	return ok and result == true
end

return table.freeze(Runtime)
