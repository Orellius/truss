--!strict

-- In-memory transport for `Net` tests supporting reliable delivery, named
-- folder isolation, unreliable drop/reordering, and RPC timeouts.

local Net = require("@truss/Net")
local Signal = require("@truss/Signal")

type FolderLike = Net.FolderLike
type MockFolderLike = Net.MockFolderLike
type RemoteLike = Net.RemoteLike
type MockRemoteLike = Net.MockRemoteLike
type TransportLike = Net.TransportLike
type EventLike = Net.EventLike<...unknown>
type AnySignal = Signal.Signal<...unknown>

type FolderRecord = {
	read folder: MockFolderLike,
	read children: { [string]: MockRemoteLike },
}

local DEFAULT_FOLDER_NAME = "TrussNet"

local function getOrCreateSignal(map: { [string]: AnySignal }, key: string): AnySignal
	local existing = map[key]
	if existing ~= nil then
		return existing
	end
	local created: AnySignal = Signal.new()
	map[key] = created
	return created
end

local function makeRemoteKey(folderName: string, remoteName: string): string
	if folderName == DEFAULT_FOLDER_NAME then
		return remoteName
	end
	return `{folderName}\0{remoteName}`
end

local function isRpcChannel(key: string): boolean
	local tail = string.match(key, "([^%z]+)$") or key
	return tail == "__truss_rpc_req" or tail == "__truss_rpc_res"
end

type MockTransportFields = {
	dropUnreliable: boolean,
	dropRpc: boolean,
	holdUnreliable: boolean,
	_folders: { [string]: FolderRecord },
	_unreliable: { [string]: boolean },
	_heldQueue: { () -> () },
	_serverSignals: { [string]: AnySignal },
	_clientSignals: { [Player]: { [string]: AnySignal } },
	read folder: (name: string, create: boolean) -> FolderLike,
	read remote: (folder: FolderLike, name: string, unreliable: boolean?) -> RemoteLike,
}

local MockTransport = {}
MockTransport.__index = MockTransport

export type MockTransport = typeof(setmetatable({} :: MockTransportFields, MockTransport))

function MockTransport._deliver(self: MockTransport, key: string, signal: AnySignal?, ...: unknown)
	if signal == nil then
		return
	end
	if self.dropRpc and isRpcChannel(key) then
		return
	end
	local isUnreliable = self._unreliable[key] == true
	if isUnreliable and self.dropUnreliable then
		return
	end
	if isUnreliable and self.holdUnreliable then
		local args: { unknown } = { ... }
		local count = select("#", ...)
		table.insert(self._heldQueue, function()
			signal:fire(table.unpack(args, 1, count))
		end)
		return
	end
	signal:fire(...)
end

function MockTransport._makeRemote(
	self: MockTransport,
	key: string,
	displayName: string,
	boundPlayer: Player?
): MockRemoteLike
	local onServerEvent: EventLike = {
		Connect = function(_self: EventLike, callback: (...unknown) -> ()): unknown
			return getOrCreateSignal(self._serverSignals, key):connect(callback)
		end,
	}

	local onClientEvent: EventLike = {
		Connect = function(_self: EventLike, callback: (...unknown) -> ()): unknown
			local player = assert(boundPlayer, "MockTransport: use clientFor")
			local byKey = self._clientSignals[player]
			if byKey == nil then
				byKey = {}
				self._clientSignals[player] = byKey
			end
			return getOrCreateSignal(byKey, key):connect(callback)
		end,
	}

	return {
		Name = displayName,
		Parent = nil :: unknown,
		OnServerEvent = onServerEvent,
		OnClientEvent = onClientEvent,

		FireServer = function(_self: MockRemoteLike, ...: unknown)
			local player = assert(boundPlayer, "MockTransport: use clientFor")
			self:_deliver(key, getOrCreateSignal(self._serverSignals, key), player, ...)
		end,

		FireClient = function(_self: MockRemoteLike, player: Player, ...: unknown)
			local byKey = self._clientSignals[player]
			local signal = if byKey ~= nil then byKey[key] else nil
			self:_deliver(key, signal, ...)
		end,

		FireAllClients = function(_self: MockRemoteLike, ...: unknown)
			for _, byKey in table.clone(self._clientSignals) do
				self:_deliver(key, byKey[key], ...)
			end
		end,
	}
end

function MockTransport._resolveRemote(
	self: MockTransport,
	boundPlayer: Player?,
	folderLike: FolderLike,
	name: string,
	unreliable: boolean?
): RemoteLike
	assert(typeof(folderLike) ~= "Instance", "MockTransport: unexpected Roblox Instance folder")
	local record = self._folders[folderLike.Name]
	assert(record ~= nil and record.folder == folderLike, `MockTransport: unknown folder '{folderLike.Name}'`)

	local key = makeRemoteKey(folderLike.Name, name)
	if unreliable == nil then
		local existing = record.children[name]
		assert(existing ~= nil, `MockTransport: missing '{name}'`)
		if boundPlayer ~= nil then
			return self:_makeRemote(key, name, boundPlayer)
		end
		return existing
	end

	self._unreliable[key] = unreliable
	local created = self:_makeRemote(key, name, nil)
	created.Parent = folderLike
	record.children[name] = created
	return created
end

function MockTransport._makeRemoteResolver(self: MockTransport, boundPlayer: Player?)
	return function(folderLike: FolderLike, name: string, unreliable: boolean?): RemoteLike
		return self:_resolveRemote(boundPlayer, folderLike, name, unreliable)
	end
end

-- Creates a new in-memory MockTransport.
function MockTransport.new(): MockTransport
	local self: MockTransport

	local function resolveFolder(name: string, create: boolean): FolderLike
		if not create then
			local record = self._folders[name]
			assert(record ~= nil and record.folder.Parent ~= nil, `MockTransport: '{name}' not published`)
			return record.folder
		end

		local folder: MockFolderLike
		folder = {
			Name = name,
			Parent = nil :: unknown,
			Destroy = function(target: MockFolderLike)
				target.Parent = nil
				local current = self._folders[name]
				if current ~= nil and current.folder == target then
					self._folders[name] = nil
				end
			end,
		}
		self._folders[name] = { folder = folder, children = {} }
		return folder
	end

	self = setmetatable({
		dropUnreliable = false,
		dropRpc = false,
		holdUnreliable = false,
		_folders = {} :: { [string]: FolderRecord },
		_unreliable = {} :: { [string]: boolean },
		_heldQueue = {} :: { () -> () },
		_serverSignals = {} :: { [string]: AnySignal },
		_clientSignals = {} :: { [Player]: { [string]: AnySignal } },
		folder = resolveFolder,
		remote = function(folderLike: FolderLike, name: string, unreliable: boolean?): RemoteLike
			return self:_resolveRemote(nil, folderLike, name, unreliable)
		end,
	}, MockTransport)

	return self
end

-- Returns a client-scoped `TransportLike` bound to `player`.
function MockTransport.clientFor(self: MockTransport, player: Player): TransportLike
	return {
		folder = self.folder,
		remote = self:_makeRemoteResolver(player),
	}
end

-- Injects a raw server-bound frame on `remoteName` (use `"Folder\0name"` for
-- non-default folders) to simulate an untrusted client.
function MockTransport.sendRaw(self: MockTransport, player: Player, remoteName: string, ...: unknown)
	self:_deliver(remoteName, getOrCreateSignal(self._serverSignals, remoteName), player, ...)
end

-- Delivers queued unreliable frames (in reverse order when `reverse = true`).
function MockTransport.flushUnreliable(self: MockTransport, reverse: boolean?)
	local queue = table.clone(self._heldQueue)
	table.clear(self._heldQueue)
	for index = 1, #queue do
		local slot = if reverse then #queue - index + 1 else index
		queue[slot]()
	end
end

-- Returns sorted remote names inside `folderName` (default `"TrussNet"`).
function MockTransport.remoteNames(self: MockTransport, folderName: string?): { string }
	local record = self._folders[folderName or DEFAULT_FOLDER_NAME]
	local names: { string } = {}
	if record == nil then
		return names
	end
	for name in record.children do
		table.insert(names, name)
	end
	table.sort(names)
	return names
end

return table.freeze(MockTransport)
