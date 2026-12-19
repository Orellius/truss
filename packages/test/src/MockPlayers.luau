--!strict

-- In-memory stand-in for Roblox's `Players` service for headless Lune tests.

local Net = require("@truss/Net")
local Signal = require("@truss/Signal")

type PlayerEvent = Net.EventLike<Player>

local function wrapSignal(signal: Signal.Signal<Player>): PlayerEvent
	return {
		Connect = function(_self: PlayerEvent, callback: (Player) -> ()): unknown
			return signal:connect(callback)
		end,
	}
end

type MockPlayersFields = {
	_added: Signal.Signal<Player>,
	_removing: Signal.Signal<Player>,
	_list: { Player },
	_count: number,
	read PlayerAdded: PlayerEvent,
	read PlayerRemoving: PlayerEvent,
	read GetPlayers: (self: Net.MockPlayersLike) -> { Player },
}

local MockPlayers = {}
MockPlayers.__index = MockPlayers

export type MockPlayers = typeof(setmetatable({} :: MockPlayersFields, MockPlayers))

-- Creates a new empty MockPlayers registry.
function MockPlayers.new(): MockPlayers
	local added: Signal.Signal<Player> = Signal.new()
	local removing: Signal.Signal<Player> = Signal.new()
	local list: { Player } = {}

	return setmetatable({
		_added = added,
		_removing = removing,
		_list = list,
		_count = 0,
		PlayerAdded = wrapSignal(added),
		PlayerRemoving = wrapSignal(removing),
		GetPlayers = function(_self: Net.MockPlayersLike): { Player }
			return table.clone(list)
		end,
	}, MockPlayers)
end

-- Adds a synthetic player and fires `PlayerAdded`.
function MockPlayers.add(self: MockPlayers, name: string?, userId: number?): Player
	self._count += 1
	local record: unknown = {
		Name = name or `Player{self._count}`,
		UserId = userId or self._count,
	}
	local player = record :: Player
	table.insert(self._list, player)
	self._added:fire(player)
	return player
end

-- Removes an existing synthetic player and fires `PlayerRemoving`.
function MockPlayers.remove(self: MockPlayers, player: Player)
	local index = table.find(self._list, player)
	if index == nil then
		return
	end
	table.remove(self._list, index)
	self._removing:fire(player)
end

return table.freeze(MockPlayers)
