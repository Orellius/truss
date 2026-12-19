--!strict

-- Contract-first, fail-closed networking layer built over RemoteEvent and
-- UnreliableRemoteEvent (never RemoteFunction or InvokeClient). Enforces
-- separate static ServerHandle / ClientHandle types, runtime `__index` guards,
-- global and per-endpoint token buckets, shared RPC framing with timeouts and
-- `maxPending`, `inFlight` locks, ordered unreliable sequence filtering,
-- aggregated `onReject` reporting, and deferred folder publishing.

local RateLimit = require("./RateLimit")
local Runtime = require("./Runtime")
local Schema = require("./Schema")
local Scope = require("./Scope")

type AnySchema = Schema.AnySchema

export type PlayersLike = Runtime.PlayersLike
export type MockPlayersLike = Runtime.MockPlayersLike
export type EventLike<Args...> = Runtime.EventLike<Args...>

export type MockFolderLike = {
	Name: string,
	Parent: unknown,
	read Destroy: (self: MockFolderLike) -> (),
}

export type FolderLike = Folder | MockFolderLike

export type MockRemoteLike = {
	Name: string,
	Parent: unknown,
	read OnServerEvent: EventLike<...unknown>,
	read OnClientEvent: EventLike<...unknown>,
	read FireServer: (self: MockRemoteLike, ...unknown) -> (),
	read FireClient: (self: MockRemoteLike, player: Player, ...unknown) -> (),
	read FireAllClients: (self: MockRemoteLike, ...unknown) -> (),
}

export type RemoteLike = RemoteEvent | UnreliableRemoteEvent | MockRemoteLike

export type TransportLike = {
	read folder: (name: string, create: boolean) -> FolderLike,
	read remote: (folder: FolderLike, name: string, unreliable: boolean?) -> RemoteLike,
}

export type RateLimitConfig = {
	read burst: number,
	read perSec: number,
}

export type UnlimitedRate = {
	read _unlimited: true,
}

export type RateSpec = RateLimitConfig | UnlimitedRate

export type ErrorCode = "INVALID" | "RATE_LIMITED" | "BUSY" | "TIMEOUT" | "INTERNAL"

export type RpcResult<T> =
	{
		read ok: true,
		read data: T,
	}
	| {
		read ok: false,
		read code: ErrorCode,
	}

export type RejectEntry = {
	read player: Player,
	read endpoint: string,
	read code: ErrorCode,
	count: number,
}

export type C2SEndpoint<T> = {
	read _kind: "c2s",
	read _schema: Schema.Schema<T>,
	read _type: (value: T) -> T,
}

export type S2CEndpoint<T> = {
	read _kind: "s2c",
	read _schema: Schema.Schema<T>,
	read _type: (value: T) -> T,
}

export type RpcEndpoint<Req, Res> = {
	read _kind: "rpc",
	read _schema: Schema.Schema<Req>,
	read _response: Schema.Schema<Res>,
	read _reqType: (value: Req) -> Req,
	read _resType: (value: Res) -> Res,
}

export type C2SOptions = {
	read rate: RateSpec,
	read inFlight: boolean?,
	read name: string?,
}

export type C2SUnreliableOptions = {
	read rate: RateSpec,
	read maxBytes: number?,
	read ordered: boolean?,
	read inFlight: boolean?,
	read name: string?,
}

export type S2COptions = {
	read name: string?,
}

export type S2CUnreliableOptions = {
	read maxBytes: number?,
	read ordered: boolean?,
	read name: string?,
}

export type RpcOptions = {
	read rate: RateSpec,
	read timeout: number?,
	read inFlight: boolean?,
	read name: string?,
}

export type ServerOptions = {
	read name: string?,
	read transport: TransportLike?,
	read parent: unknown?,
	read clock: (() -> number)?,
	read after: Runtime.AfterFn?,
	read players: PlayersLike?,
	read globalRate: RateSpec?,
	read maxPending: number?,
	read checkOutgoing: boolean?,
	read rejectWindow: number?,
	read onReject: ((entries: { RejectEntry }) -> ())?,
	read onError: Runtime.ErrorHandler?,
}

export type ClientOptions = {
	read name: string?,
	read transport: TransportLike?,
	read parent: unknown?,
	read after: Runtime.AfterFn?,
	read timeout: number?,
}

export type ServerHandle = {
	read folder: FolderLike,
	read on: <T>(self: ServerHandle, endpoint: C2SEndpoint<T>, handler: (player: Player, data: T) -> ()) -> () -> (),
	read fire: <T>(self: ServerHandle, endpoint: S2CEndpoint<T>, player: Player, data: T) -> (),
	read fireAll: <T>(self: ServerHandle, endpoint: S2CEndpoint<T>, data: T) -> (),
	read handle: <Req, Res>(
		self: ServerHandle,
		endpoint: RpcEndpoint<Req, Res>,
		handler: (player: Player, req: Req) -> Res
	) -> () -> (),
	read publish: (self: ServerHandle, parent: unknown?) -> (),
	read evict: (self: ServerHandle, player: Player) -> (),
	read flushRejects: (self: ServerHandle) -> (),
	read destroy: (self: ServerHandle) -> (),
}

export type ClientHandle = {
	read fire: <T>(self: ClientHandle, endpoint: C2SEndpoint<T>, data: T) -> (),
	read on: <T>(self: ClientHandle, endpoint: S2CEndpoint<T>, listener: (data: T) -> ()) -> () -> (),
	read call: <Req, Res>(
		self: ClientHandle,
		endpoint: RpcEndpoint<Req, Res>,
		req: Req,
		timeout: number?
	) -> RpcResult<Res>,
	read destroy: (self: ClientHandle) -> (),
}

export type Contract<Endpoints> = {
	read endpoints: Endpoints,
	read mountServer: (options: ServerOptions?) -> ServerHandle,
	read mountClient: (options: ClientOptions?) -> ClientHandle,
}

type EndpointKind = "c2s" | "s2c" | "rpc"

type EndpointSpec = {
	read kind: EndpointKind,
	read unreliable: boolean,
	read schema: AnySchema,
	read response: AnySchema?,
	read rate: unknown,
	read maxBytes: unknown,
	read ordered: boolean,
	read inFlight: boolean,
	read timeout: unknown,
	read name: unknown,
}

type EndpointDef = {
	read name: string,
	read kind: EndpointKind,
	read schema: AnySchema,
	read response: AnySchema?,
	read timeout: number?,
	read rate: RateLimitConfig?,
	read unreliable: boolean,
	read ordered: boolean,
	read inFlight: boolean,
}

type CompiledContract = {
	read defs: { EndpointDef },
	read byRef: { [unknown]: EndpointDef },
	read rpcByName: { [string]: EndpointDef },
}

type AliveToken = {
	alive: boolean,
}

type ServerPending = {
	count: number,
	ids: { [number]: boolean },
}

type RpcContext = {
	read pending: ServerPending,
	read requestId: number,
	read replyRemote: RemoteLike,
}

type ClientPending = {
	thread: thread?,
	cancel: (() -> ())?,
	done: boolean,
	result: RpcResult<unknown>?,
}

type ClientListenerEntry = {
	read callback: (data: unknown) -> (),
	active: boolean,
}

type ErasedHandler = (player: Player, data: unknown) -> unknown

local RPC_REQ_REMOTE = "__truss_rpc_req"
local RPC_RES_REMOTE = "__truss_rpc_res"
local MAX_UNRELIABLE_BYTES = 900
local DEFAULT_FOLDER_NAME = "TrussNet"
local DEFAULT_GLOBAL_RATE: RateLimitConfig = table.freeze({ burst = 200, perSec = 200 })
local DEFAULT_MAX_PENDING = 8
local DEFAULT_REJECT_WINDOW_SECONDS = 1
local DEFAULT_RPC_TIMEOUT_SECONDS = 5
local GLOBAL_BUCKET_KEY = "\0global"
local U32_MAX = Runtime.U32_MAX
local U32_MOD = Runtime.U32_MOD
local U32_HALF = Runtime.U32_HALF

local UNLIMITED: UnlimitedRate = table.freeze({ _unlimited = true :: true })

-- Weak-keyed side table storing private endpoint metadata so public endpoint
-- handles stay strictly typed and immutable without exposing internal `_opts`.
local endpointSpecs: { [unknown]: EndpointSpec } = setmetatable({}, { __mode = "k" })

local function getOrCreateSubMap<K, V>(parent: { [K]: { [string]: V } }, key: K): { [string]: V }
	local existing = parent[key]
	if existing ~= nil then
		return existing
	end
	local created: { [string]: V } = {}
	parent[key] = created
	return created
end

local function isNewerSequence(sequence: number, lastSequence: number?): boolean
	if lastSequence == nil then
		return true
	end
	local delta = (sequence - lastSequence) % U32_MOD
	return delta > 0 and delta < U32_HALF
end

local function allowsOmittedPayload(schema: AnySchema): boolean
	return schema.kind == "void" or schema.kind == "optional"
end

local function validateRateSpec(rate: unknown, label: string): RateLimitConfig?
	if rate == UNLIMITED then
		return nil
	end
	assert(type(rate) == "table", `Net: '{label}' invalid rate`)
	local record = rate :: { [string]: unknown }
	local burst = record.burst
	local perSec = record.perSec
	assert(Runtime.isFiniteNonNegative(burst) and Runtime.isFiniteNonNegative(perSec), `Net: '{label}' invalid rate`)
	return { burst = burst :: number, perSec = perSec :: number }
end

local function defaultCheckOutgoing(): boolean
	return not Runtime.hasGame or Runtime.isStudio()
end

local function connectServerEvent(remote: RemoteLike, callback: (player: Player, ...unknown) -> ()): unknown
	if typeof(remote) ~= "Instance" then
		local mock: MockRemoteLike = remote
		return mock.OnServerEvent:Connect(function(rawPlayer: unknown, ...: unknown)
			callback(rawPlayer :: Player, ...)
		end)
	end
	if remote:IsA("RemoteEvent") then
		return remote.OnServerEvent:Connect(callback)
	end
	return (remote :: UnreliableRemoteEvent).OnServerEvent:Connect(callback)
end

local function connectClientEvent(remote: RemoteLike, callback: (...unknown) -> ()): unknown
	if typeof(remote) ~= "Instance" then
		local mock: MockRemoteLike = remote
		return mock.OnClientEvent:Connect(callback)
	end
	if remote:IsA("RemoteEvent") then
		return remote.OnClientEvent:Connect(callback)
	end
	return (remote :: UnreliableRemoteEvent).OnClientEvent:Connect(callback)
end

local function fireServer(remote: RemoteLike, ...: unknown)
	if typeof(remote) ~= "Instance" then
		local mock: MockRemoteLike = remote
		mock:FireServer(...)
		return
	end
	if remote:IsA("RemoteEvent") then
		remote:FireServer(...)
		return
	end
	(remote :: UnreliableRemoteEvent):FireServer(...)
end

local function fireClient(remote: RemoteLike, player: Player, ...: unknown)
	if typeof(remote) ~= "Instance" then
		local mock: MockRemoteLike = remote
		mock:FireClient(player, ...)
		return
	end
	if remote:IsA("RemoteEvent") then
		remote:FireClient(player, ...)
		return
	end
	(remote :: UnreliableRemoteEvent):FireClient(player, ...)
end

local function fireAllClients(remote: RemoteLike, ...: unknown)
	if typeof(remote) ~= "Instance" then
		local mock: MockRemoteLike = remote
		mock:FireAllClients(...)
		return
	end
	if remote:IsA("RemoteEvent") then
		remote:FireAllClients(...)
		return
	end
	(remote :: UnreliableRemoteEvent):FireAllClients(...)
end

local function setFolderParent(folder: FolderLike, parent: unknown)
	if typeof(folder) == "Instance" then
		folder.Parent = if typeof(parent) == "Instance" then parent else nil
		return
	end
	folder.Parent = if parent ~= nil then parent else true
end

local function createRobloxTransport(parent: unknown?): TransportLike
	local root = (parent or Runtime.getReplicatedStorage()) :: Instance

	local function folder(name: string, create: boolean): FolderLike
		if create then
			local created = Instance.new("Folder")
			created.Name = name
			return created
		end
		local existing = root:WaitForChild(name)
		assert(existing:IsA("Folder"), `Net: expected Folder named '{name}'`)
		return existing
	end

	local function remote(folderLike: FolderLike, name: string, unreliable: boolean?): RemoteLike
		assert(typeof(folderLike) == "Instance", "Net: Roblox transport requires a Folder Instance")
		if unreliable == nil then
			local existing = folderLike:WaitForChild(name)
			if existing:IsA("RemoteEvent") then
				return existing
			end
			assert(existing:IsA("UnreliableRemoteEvent"), `Net: expected RemoteEvent named '{name}'`)
			return existing
		end
		if unreliable then
			local created = Instance.new("UnreliableRemoteEvent")
			created.Name = name
			created.Parent = folderLike
			return created
		end
		local created = Instance.new("RemoteEvent")
		created.Name = name
		created.Parent = folderLike
		return created
	end

	return { folder = folder, remote = remote }
end

local function encodeOutgoing(schema: AnySchema, data: unknown, checkOutgoing: boolean, label: string): unknown
	local encodeFn = schema.encode
	if encodeFn ~= nil then
		return encodeFn(data)
	end
	if checkOutgoing then
		local ok, reason = schema.check(data)
		assert(ok, `Net: invalid outgoing '{label}': {reason}`)
	end
	return data
end

local function decodeIncoming(schema: AnySchema, value: unknown): (boolean, unknown)
	if schema.encode ~= nil then
		return schema.check(value)
	end
	return true, value
end

local function resolveEndpoint(
	byRef: { [unknown]: EndpointDef },
	endpoint: unknown,
	expectedKind: EndpointKind
): EndpointDef
	local def = byRef[endpoint]
	assert(def ~= nil and def.kind == expectedKind, `Net: expected {expectedKind} endpoint`)
	return def
end

local function guardHandle<T>(side: string, methods: T): T
	local function onMissing(_self: unknown, key: unknown)
		error(`Net: method '{key}' is not available on {side} handle`, 2)
	end
	local raw: any = methods -- truss-any: attach throwing __index guard to typed handle
	local tableRef: { [string]: unknown } = raw
	setmetatable(raw, { __index = onMissing })
	table.freeze(tableRef)
	return methods
end

local function mountServer(compiled: CompiledContract, options: ServerOptions?): ServerHandle
	local config: ServerOptions = options or {}
	local scope = Scope.new()
	local transport = config.transport or createRobloxTransport(config.parent)
	local clock = config.clock or os.clock
	local afterFn = config.after or Runtime.scheduleAfter
	local onReject = config.onReject
	local onError = config.onError or Runtime.warnError

	local globalRateConfig = if config.globalRate ~= nil
		then validateRateSpec(config.globalRate, "global")
		else DEFAULT_GLOBAL_RATE
	local globalBucket: RateLimit.RateLimit<Player>? = nil
	if globalRateConfig ~= nil then
		globalBucket = RateLimit.new(globalRateConfig.burst, globalRateConfig.perSec, clock)
	end

	local maxPending = if config.maxPending ~= nil then config.maxPending else DEFAULT_MAX_PENDING
	local rejectWindow = if config.rejectWindow ~= nil then config.rejectWindow else DEFAULT_REJECT_WINDOW_SECONDS
	assert(
		Runtime.isFiniteNonNegative(maxPending) and Runtime.isFiniteNonNegative(rejectWindow),
		"Net: maxPending and rejectWindow must be finite >= 0"
	)
	local checkOutgoing = if config.checkOutgoing ~= nil then config.checkOutgoing else defaultCheckOutgoing()
	local folder = scope:add(transport.folder(config.name or DEFAULT_FOLDER_NAME, true))

	local remotes: { [string]: RemoteLike } = {}
	local buckets: { [string]: RateLimit.RateLimit<Player> } = {}
	if globalBucket ~= nil then
		buckets[GLOBAL_BUCKET_KEY] = globalBucket
	end

	local handlers: { [string]: ErasedHandler } = {}
	local aliveTokens: { [Player]: AliveToken } = {}
	local pendingByPlayer: { [Player]: ServerPending } = {}
	local busyByPlayer: { [Player]: { [string]: boolean } } = {}
	local seqInByPlayer: { [Player]: { [string]: number } } = {}
	local seqOutByPlayer: { [Player]: { [string]: number } } = {}
	local rejectsByPlayer: { [Player]: { [string]: RejectEntry } } = {}

	local cancelRejectTimer: (() -> ())? = nil
	local published = false
	local hasRpc = false

	local function flushRejects()
		Runtime.callOptional(cancelRejectTimer)
		cancelRejectTimer = nil
		if onReject == nil or next(rejectsByPlayer) == nil then
			table.clear(rejectsByPlayer)
			return
		end
		local batch: { RejectEntry } = {}
		for _, entriesByKey in rejectsByPlayer do
			for _, entry in entriesByKey do
				table.insert(batch, entry)
			end
		end
		table.clear(rejectsByPlayer)
		onReject(batch)
	end

	local function recordReject(
		player: Player,
		endpointName: string,
		code: ErrorCode,
		replyRemote: RemoteLike?,
		requestId: unknown?
	)
		if onReject ~= nil and not scope:isDead() then
			local wasEmpty = next(rejectsByPlayer) == nil
			local byKey = getOrCreateSubMap(rejectsByPlayer, player)
			local key = `{endpointName}\0{code}`
			local entry = byKey[key]
			if entry == nil then
				entry = { player = player, endpoint = endpointName, code = code, count = 0 }
				byKey[key] = entry
			end
			entry.count += 1
			if wasEmpty then
				cancelRejectTimer = afterFn(rejectWindow, flushRejects)
			end
		end

		if replyRemote ~= nil and Runtime.isU32(requestId) then
			fireClient(replyRemote, player, requestId, false, code)
		end
	end

	local function dispatch(def: EndpointDef, player: Player, rawPayload: unknown, sequence: number?, rpc: RpcContext?)
		local ok, parsed = def.schema.check(rawPayload)
		if not ok then
			local reply = if rpc ~= nil then rpc.replyRemote else nil
			local reqId: unknown = if rpc ~= nil then rpc.requestId else nil
			recordReject(player, def.name, "INVALID", reply, reqId)
			return
		end

		if sequence ~= nil then
			getOrCreateSubMap(seqInByPlayer, player)[def.name] = sequence
		end

		local handler = handlers[def.name]
		if handler == nil then
			if rpc ~= nil then
				onError(`Net: missing rpc handler '{def.name}'`)
				fireClient(rpc.replyRemote, player, rpc.requestId, false, "INTERNAL")
			end
			return
		end

		local token = aliveTokens[player]
		if token == nil then
			token = { alive = true }
			aliveTokens[player] = token
		end

		if rpc ~= nil then
			rpc.pending.ids[rpc.requestId] = true
			rpc.pending.count += 1
		end
		if def.inFlight then
			getOrCreateSubMap(busyByPlayer, player)[def.name] = true
		end

		local activeToken = token
		local function runHandler()
			local callOk, result = pcall(handler, player, parsed)
			if not activeToken.alive then
				return
			end

			if rpc ~= nil then
				rpc.pending.ids[rpc.requestId] = nil
				rpc.pending.count -= 1
			end
			if def.inFlight then
				local busy = busyByPlayer[player]
				if busy ~= nil then
					busy[def.name] = nil
				end
			end

			if not callOk then
				onError(`Net: '{def.name}' failed: {result}`)
				if rpc ~= nil and not scope:isDead() then
					fireClient(rpc.replyRemote, player, rpc.requestId, false, "INTERNAL")
				end
				return
			end

			if rpc == nil or scope:isDead() then
				return
			end

			local encodeOk, wire = pcall(encodeOutgoing, def.response :: AnySchema, result, checkOutgoing, def.name)
			if not encodeOk then
				onError(`Net: '{def.name}' invalid response: {wire}`)
				fireClient(rpc.replyRemote, player, rpc.requestId, false, "INTERNAL")
				return
			end

			fireClient(rpc.replyRemote, player, rpc.requestId, true, wire)
		end

		Runtime.resumeThread(coroutine.create(runHandler), onError)
	end

	local function evictPlayer(player: Player)
		local token = aliveTokens[player]
		if token ~= nil then
			token.alive = false
			aliveTokens[player] = nil
		end
		for _, bucket in buckets do
			bucket:evict(player)
		end
		pendingByPlayer[player] = nil
		busyByPlayer[player] = nil
		seqInByPlayer[player] = nil
		seqOutByPlayer[player] = nil
	end

	for _, def in compiled.defs do
		if def.rate ~= nil then
			buckets[def.name] = RateLimit.new(def.rate.burst, def.rate.perSec, clock)
		end

		if def.kind == "rpc" then
			hasRpc = true
			continue
		end

		local remote = transport.remote(folder, def.name, def.unreliable)
		remotes[def.name] = remote

		if def.kind == "c2s" then
			local expectedArgs = if def.ordered then 2 else 1
			local allowOmit = allowsOmittedPayload(def.schema)
			local endpointBucket = buckets[def.name]

			scope:add(connectServerEvent(remote, function(player: Player, ...: unknown)
				if scope:isDead() then
					return
				end

				local argCount = select("#", ...)
				local arg1, arg2 = ...

				-- DMN rows 1-2: global then endpoint rate limit.
				if
					(globalBucket ~= nil and not globalBucket:allow(player))
					or (endpointBucket ~= nil and not endpointBucket:allow(player))
				then
					recordReject(player, def.name, "RATE_LIMITED")
					return
				end

				-- DMN row 4: arity and sequence framing.
				local badArity = argCount ~= expectedArgs and not (allowOmit and argCount == expectedArgs - 1)
				if badArity or (def.ordered and not Runtime.isU32(arg1)) then
					recordReject(player, def.name, "INVALID")
					return
				end

				if def.ordered then
					local lastSeqMap = seqInByPlayer[player]
					local lastSeq = if lastSeqMap ~= nil then lastSeqMap[def.name] else nil
					if not isNewerSequence(arg1 :: number, lastSeq) then
						return
					end
				end

				-- DMN row 5: inFlight lock check.
				local busy = busyByPlayer[player]
				if def.inFlight and busy ~= nil and busy[def.name] then
					recordReject(player, def.name, "BUSY")
					return
				end

				local payload = if def.ordered then arg2 else arg1
				local sequence: number? = if def.ordered then arg1 :: number else nil
				dispatch(def, player, payload, sequence, nil)
			end))
		end
	end

	if hasRpc then
		local rpcReq = transport.remote(folder, RPC_REQ_REMOTE, false)
		local rpcRes = transport.remote(folder, RPC_RES_REMOTE, false)

		scope:add(connectServerEvent(rpcReq, function(player: Player, ...: unknown)
			if scope:isDead() then
				return
			end

			local argCount = select("#", ...)
			local rawName, rawId, payload = ...
			local def = if type(rawName) == "string" then compiled.rpcByName[rawName] else nil

			-- DMN row 1: global bucket (silent drop prevents flood amplification).
			if globalBucket ~= nil and not globalBucket:allow(player) then
				recordReject(player, if def ~= nil then def.name else "_rpc", "RATE_LIMITED")
				return
			end

			if def == nil then
				recordReject(player, "_rpc", "INVALID", rpcRes, rawId)
				return
			end

			-- DMN row 2: endpoint bucket.
			local endpointBucket = buckets[def.name]
			if endpointBucket ~= nil and not endpointBucket:allow(player) then
				recordReject(player, def.name, "RATE_LIMITED", rpcRes, rawId)
				return
			end

			if not Runtime.isU32(rawId) then
				recordReject(player, def.name, "INVALID")
				return
			end

			local requestId = rawId :: number
			local pending = pendingByPlayer[player]
			if pending == nil then
				pending = { count = 0, ids = {} }
				pendingByPlayer[player] = pending
			end

			-- DMN row 3: duplicate requestId (silent) or maxPending exceeded.
			if pending.ids[requestId] then
				recordReject(player, def.name, "BUSY")
				return
			end
			if pending.count >= maxPending then
				recordReject(player, def.name, "BUSY", rpcRes, requestId)
				return
			end

			-- DMN row 4: arity check.
			local allowOmit = allowsOmittedPayload(def.schema)
			local badArity = argCount ~= 3 and not (allowOmit and argCount == 2)
			if badArity then
				recordReject(player, def.name, "INVALID", rpcRes, requestId)
				return
			end

			-- DMN row 5: inFlight lock check.
			local busy = busyByPlayer[player]
			if def.inFlight and busy ~= nil and busy[def.name] then
				recordReject(player, def.name, "BUSY", rpcRes, requestId)
				return
			end

			dispatch(def, player, payload, nil, {
				pending = pending,
				requestId = requestId,
				replyRemote = rpcRes,
			})
		end))
	end

	-- Lazy lookup avoids calling GetService("Players") when caller supplied `players`.
	local players: PlayersLike? = config.players
	if players == nil and config.transport == nil then
		players = Runtime.getPlayersService()
	end
	if players ~= nil then
		scope:add(Runtime.onPlayerRemoving(players, evictPlayer))
	end

	local function registerHandler(kind: EndpointKind, endpoint: unknown, handler: ErasedHandler): () -> ()
		local name = resolveEndpoint(compiled.byRef, endpoint, kind).name
		assert(handlers[name] == nil, `Net: duplicate handler '{name}'`)
		handlers[name] = handler
		return function()
			if handlers[name] == handler then
				handlers[name] = nil
			end
		end
	end

	local function sendToPlayer(def: EndpointDef, player: Player, wire: unknown)
		if def.ordered then
			local seqMap = getOrCreateSubMap(seqOutByPlayer, player)
			local nextSeq = ((seqMap[def.name] or 0) % U32_MAX) + 1
			seqMap[def.name] = nextSeq
			fireClient(remotes[def.name], player, nextSeq, wire)
			return
		end
		fireClient(remotes[def.name], player, wire)
	end

	local server: ServerHandle = {
		folder = folder,

		on = function<T>(_self: ServerHandle, endpoint: C2SEndpoint<T>, handler: (Player, T) -> ()): () -> ()
			return registerHandler("c2s", endpoint, function(player: Player, data: unknown): unknown
				handler(player, data :: T)
				return nil
			end)
		end,

		handle = function<Req, Res>(
			_self: ServerHandle,
			endpoint: RpcEndpoint<Req, Res>,
			handler: (Player, Req) -> Res
		): () -> ()
			return registerHandler("rpc", endpoint, function(player: Player, data: unknown): unknown
				return handler(player, data :: Req)
			end)
		end,

		fire = function<T>(_self: ServerHandle, endpoint: S2CEndpoint<T>, player: Player, data: T)
			local def = resolveEndpoint(compiled.byRef, endpoint, "s2c")
			local wire = encodeOutgoing(def.schema, data, checkOutgoing, def.name)
			sendToPlayer(def, player, wire)
		end,

		fireAll = function<T>(_self: ServerHandle, endpoint: S2CEndpoint<T>, data: T)
			local def = resolveEndpoint(compiled.byRef, endpoint, "s2c")
			local wire = encodeOutgoing(def.schema, data, checkOutgoing, def.name)
			if def.ordered then
				assert(players ~= nil, "Net: ordered fireAll requires players")
				for _, player in Runtime.getPlayers(players) do
					sendToPlayer(def, player, wire)
				end
				return
			end
			fireAllClients(remotes[def.name], wire)
		end,

		publish = function(_self: ServerHandle, parent: unknown?)
			assert(not scope:isDead(), "Net: cannot publish destroyed server")
			if published then
				return
			end
			published = true
			local target: unknown = parent or config.parent or Runtime.getReplicatedStorage()
			setFolderParent(folder, target)
		end,

		evict = function(_self: ServerHandle, player: Player)
			evictPlayer(player)
		end,

		flushRejects = function(_self: ServerHandle)
			flushRejects()
		end,

		destroy = function(_self: ServerHandle)
			local cancel = cancelRejectTimer
			cancelRejectTimer = nil
			Runtime.callOptional(cancel)
			for _, token in aliveTokens do
				token.alive = false
			end
			table.clear(handlers)
			table.clear(aliveTokens)
			table.clear(pendingByPlayer)
			table.clear(busyByPlayer)
			table.clear(seqInByPlayer)
			table.clear(seqOutByPlayer)
			table.clear(rejectsByPlayer)
			table.clear(buckets)
			scope:clean()
		end,
	}

	return guardHandle("server", server)
end

local function mountClient(compiled: CompiledContract, options: ClientOptions?): ClientHandle
	local config: ClientOptions = options or {}
	local scope = Scope.new()
	local transport = config.transport or createRobloxTransport(config.parent)
	local afterFn = config.after or Runtime.scheduleAfter
	local folder = transport.folder(config.name or DEFAULT_FOLDER_NAME, false)

	local remotes: { [string]: RemoteLike } = {}
	local listenersByName: { [string]: { ClientListenerEntry } } = {}
	local seqIn: { [string]: number } = {}
	local seqOut: { [string]: number } = {}
	local pending: { [number]: ClientPending } = {}
	local requestCounter = 0
	local hasRpc = false

	local function finishPending(requestId: number, result: RpcResult<unknown>)
		local state = pending[requestId]
		if state == nil or state.done then
			return
		end
		state.done = true
		state.result = result
		pending[requestId] = nil
		Runtime.callOptional(state.cancel)
		if state.thread ~= nil then
			Runtime.resumeThread(state.thread, nil, result)
		end
	end

	for _, def in compiled.defs do
		if def.kind == "rpc" then
			hasRpc = true
			continue
		end

		local remote = transport.remote(folder, def.name)
		remotes[def.name] = remote

		if def.kind == "s2c" then
			local list: { ClientListenerEntry } = {}
			listenersByName[def.name] = list

			scope:add(connectClientEvent(remote, function(...: unknown)
				if scope:isDead() then
					return
				end
				local arg1, arg2 = ...
				local payload = arg1
				if def.ordered then
					if not Runtime.isU32(arg1) or not isNewerSequence(arg1 :: number, seqIn[def.name]) then
						return
					end
					seqIn[def.name] = arg1 :: number
					payload = arg2
				end

				local ok, decoded = decodeIncoming(def.schema, payload)
				if not ok then
					return
				end

				for _, entry in table.clone(list) do
					if not scope:isDead() and entry.active then
						entry.callback(decoded)
					end
				end
			end))
		end
	end

	local rpcReq: RemoteLike? = nil
	if hasRpc then
		rpcReq = transport.remote(folder, RPC_REQ_REMOTE)
		local rpcRes = transport.remote(folder, RPC_RES_REMOTE)

		scope:add(connectClientEvent(rpcRes, function(rawId: unknown, ok: unknown, body: unknown)
			if not Runtime.isU32(rawId) then
				return
			end
			local requestId = rawId :: number
			if ok == true then
				finishPending(requestId, { ok = true :: true, data = body })
			else
				local code: ErrorCode = if type(body) == "string" then body :: ErrorCode else "INTERNAL"
				finishPending(requestId, { ok = false :: false, code = code })
			end
		end))
	end

	local client: ClientHandle = {
		fire = function<T>(_self: ClientHandle, endpoint: C2SEndpoint<T>, data: T)
			local def = resolveEndpoint(compiled.byRef, endpoint, "c2s")
			local encodeFn = def.schema.encode
			local wire: unknown = if encodeFn ~= nil then encodeFn(data) else data
			if def.ordered then
				local nextSeq = ((seqOut[def.name] or 0) % U32_MAX) + 1
				seqOut[def.name] = nextSeq
				fireServer(remotes[def.name], nextSeq, wire)
				return
			end
			fireServer(remotes[def.name], wire)
		end,

		on = function<T>(_self: ClientHandle, endpoint: S2CEndpoint<T>, listener: (T) -> ()): () -> ()
			local name = resolveEndpoint(compiled.byRef, endpoint, "s2c").name
			if scope:isDead() then
				return Runtime.noop
			end
			local list = listenersByName[name]
			local entry: ClientListenerEntry = {
				callback = function(data: unknown)
					listener(data :: T)
				end,
				active = true,
			}
			table.insert(list, entry)

			return function()
				if not entry.active then
					return
				end
				entry.active = false
				Runtime.removeValue(list, entry)
			end
		end,

		call = function<Req, Res>(
			_self: ClientHandle,
			endpoint: RpcEndpoint<Req, Res>,
			req: Req,
			timeout: number?
		): RpcResult<Res>
			local def = resolveEndpoint(compiled.byRef, endpoint, "rpc")
			local activeReq = rpcReq
			if scope:isDead() or activeReq == nil then
				return { ok = false :: false, code = "TIMEOUT" :: "TIMEOUT" }
			end

			local encodeFn = def.schema.encode
			local wire: unknown = if encodeFn ~= nil then encodeFn(req) else req

			-- Re-check in case a custom `encode` destroyed the client handle.
			if scope:isDead() then
				return { ok = false :: false, code = "TIMEOUT" :: "TIMEOUT" }
			end

			requestCounter = (requestCounter % U32_MAX) + 1
			local requestId = requestCounter
			local state: ClientPending = { done = false }
			pending[requestId] = state

			local fireOk, fireErr = pcall(fireServer, activeReq, def.name, requestId, wire)
			if not fireOk then
				pending[requestId] = nil
				error(fireErr, 0)
			end

			if not state.done then
				local waitSeconds = timeout or def.timeout or config.timeout or DEFAULT_RPC_TIMEOUT_SECONDS
				state.cancel = afterFn(waitSeconds, function()
					finishPending(requestId, { ok = false :: false, code = "TIMEOUT" :: "TIMEOUT" })
				end)
			end

			if not state.done then
				state.thread = coroutine.running()
				state.result = coroutine.yield()
			end

			local result = state.result :: RpcResult<unknown>
			if result.ok and def.response ~= nil then
				local decodeOk, decoded = decodeIncoming(def.response, result.data)
				if not decodeOk then
					return { ok = false :: false, code = "INTERNAL" :: "INTERNAL" }
				end
				return { ok = true :: true, data = decoded :: Res }
			end
			return result :: RpcResult<Res>
		end,

		destroy = function(_self: ClientHandle)
			scope:clean()
			for requestId in table.clone(pending) do
				finishPending(requestId, { ok = false :: false, code = "TIMEOUT" :: "TIMEOUT" })
			end
		end,
	}

	return guardHandle("client", client)
end

type RawOptions = {
	read schema: unknown,
	read response: unknown,
	read rate: unknown,
	read maxBytes: unknown,
	read ordered: unknown,
	read inFlight: unknown,
	read timeout: unknown,
	read name: unknown,
}

local function recordEndpointSpec<T>(handle: T, kind: EndpointKind, unreliable: boolean, rawOptions: unknown): T
	local opts: RawOptions? = if type(rawOptions) == "table" then rawOptions :: RawOptions else nil
	endpointSpecs[handle] = {
		kind = kind,
		unreliable = unreliable,
		schema = (if opts ~= nil then opts.schema else nil) :: AnySchema,
		response = (if opts ~= nil then opts.response else nil) :: AnySchema?,
		rate = if opts ~= nil then opts.rate else nil,
		maxBytes = if opts ~= nil then opts.maxBytes else nil,
		ordered = opts ~= nil and opts.ordered == true,
		inFlight = opts ~= nil and opts.inFlight == true,
		timeout = if opts ~= nil then opts.timeout else nil,
		name = if opts ~= nil then opts.name else nil,
	}
	return handle
end

local Net = {}

Net.UNLIMITED = UNLIMITED
Net.MAX_UNRELIABLE_BYTES = MAX_UNRELIABLE_BYTES

-- Extracts the validated output type `T` from a schema property on an endpoint
-- options table, rejecting missing/non-Schema fields and unknown option keys.
-- selene: allow(undefined_variable)
export type function InferOptionSchema(optionsType: type, fieldName: type, allowedType: type): type
	if optionsType:is("generic") then
		return types.never
	end
	if not optionsType:is("table") then
		error("Net: endpoint options must be a table")
	end
	if optionsType:indexer() ~= nil then
		error("Net: endpoint options must use named fields")
	end
	local allowsResponse = allowedType:is("table") and allowedType:readproperty(types.singleton("timeout")) ~= nil
	if allowedType:is("table") then
		for key in optionsType:properties() do
			local keyName = if key:is("singleton") then key:value() else nil
			local isSchemaKey = keyName == "schema" or (allowsResponse and keyName == "response")
			if not isSchemaKey and allowedType:readproperty(key) == nil then
				error(`Net: unknown endpoint option '{tostring(keyName)}'`)
			end
		end
	end
	local function extractSchema(key: type): type
		local schemaType = optionsType:readproperty(key)
		if schemaType and schemaType:is("table") then
			local carrier = schemaType:readproperty(types.singleton("_type"))
			if carrier and carrier:is("function") then
				local head = carrier:returns().head
				if head and head[1] then
					return head[1]
				end
			end
		end
		local label = if key:is("singleton") then tostring(key:value()) else "schema"
		error(`Net: endpoint option '{label}' must be a Schema`)
	end
	extractSchema(types.singleton("schema"))
	if allowsResponse then
		extractSchema(types.singleton("response"))
	end
	return extractSchema(fieldName)
end

-- Verifies every entry in `Net.define(spec)` is a `c2s`, `s2c`, or `rpc` endpoint.
-- selene: allow(undefined_variable)
export type function CheckEndpoints(specType: type): type
	if specType:is("generic") then
		return specType
	end
	if not specType:is("table") then
		error("Net.define: spec must be a table of endpoints")
	end
	if specType:indexer() ~= nil then
		error("Net.define: spec must use named endpoint keys")
	end
	for key, prop in specType:properties() do
		local ep = prop.read
		local kind = if ep and ep:is("table") then ep:readproperty(types.singleton("_kind")) else nil
		local tag = if kind and kind:is("singleton") then kind:value() else nil
		if tag ~= "c2s" and tag ~= "s2c" and tag ~= "rpc" then
			local name = if key:is("singleton") then tostring(key:value()) else "?"
			error(`Net.define: entry '{name}' must be created by Net.c2s, Net.s2c, or Net.rpc`)
		end
	end
	return specType
end

local function makeEventHandle<Kind, Options, Allowed>(kind: Kind, unreliable: boolean, options: Options, _allowed: Allowed?)
	type T = InferOptionSchema<Options, "schema", Allowed>
	local schema = (if type(options) == "table" then (options :: RawOptions).schema else nil) :: Schema.Schema<T>
	local carrier = (if type(schema) == "table" then schema._type else Runtime.noop) :: (T) -> T
	local handle = table.freeze({ _kind = kind, _schema = schema, _type = carrier })
	return recordEndpointSpec(handle, kind :: EndpointKind, unreliable, options)
end

-- Declares a reliable client-to-server endpoint.
function Net.c2s<Options>(options: Options & C2SOptions): C2SEndpoint<InferOptionSchema<Options, "schema", C2SOptions>>
	return makeEventHandle("c2s" :: "c2s", false, options, nil :: C2SOptions?)
end

-- Declares an unreliable client-to-server endpoint (`maxBytes <= 900`).
function Net.c2sUnreliable<Options>(
	options: Options & C2SUnreliableOptions
): C2SEndpoint<InferOptionSchema<Options, "schema", C2SUnreliableOptions>>
	return makeEventHandle("c2s" :: "c2s", true, options, nil :: C2SUnreliableOptions?)
end

-- Declares a reliable server-to-client endpoint.
function Net.s2c<Options>(options: Options & S2COptions): S2CEndpoint<InferOptionSchema<Options, "schema", S2COptions>>
	return makeEventHandle("s2c" :: "s2c", false, options, nil :: S2COptions?)
end

-- Declares an unreliable server-to-client endpoint (`maxBytes <= 900`).
function Net.s2cUnreliable<Options>(
	options: Options & S2CUnreliableOptions
): S2CEndpoint<InferOptionSchema<Options, "schema", S2CUnreliableOptions>>
	return makeEventHandle("s2c" :: "s2c", true, options, nil :: S2CUnreliableOptions?)
end

-- Declares a request/response RPC endpoint over the shared RemoteEvent pair.
function Net.rpc<Options>(options: Options & RpcOptions): RpcEndpoint<
	InferOptionSchema<Options, "schema", RpcOptions>,
	InferOptionSchema<Options, "response", RpcOptions>
>
	type Req = InferOptionSchema<Options, "schema", RpcOptions>
	type Res = InferOptionSchema<Options, "response", RpcOptions>
	local isTbl = type(options) == "table"
	local schema = (if isTbl then (options :: RawOptions).schema else nil) :: Schema.Schema<Req>
	local response = (if isTbl then (options :: RawOptions).response else nil) :: Schema.Schema<Res>
	local handle: RpcEndpoint<Req, Res> = table.freeze({
		_kind = "rpc" :: "rpc",
		_schema = schema,
		_response = response,
		_reqType = (if type(schema) == "table" then schema._type else Runtime.noop) :: (Req) -> Req,
		_resType = (if type(response) == "table" then response._type else Runtime.noop) :: (Res) -> Res,
	})
	return recordEndpointSpec(handle, "rpc", false, options)
end

-- Compiles an endpoint map into a shared contract with distinct server and
-- client mount functions.
function Net.define<Endpoints>(spec: Endpoints): Contract<CheckEndpoints<Endpoints>>
	assert(type(spec) == "table", "Net.define: spec must be a table")
	local rawSpec = spec :: { [unknown]: unknown }

	local keys: { string } = {}
	for key in rawSpec do
		assert(type(key) == "string" and #key > 0, "Net.define: keys must be non-empty strings")
		table.insert(keys, key)
	end
	table.sort(keys)

	local seenNames: { [string]: boolean } = {}
	local defs: { EndpointDef } = {}
	local byRef: { [unknown]: EndpointDef } = {}
	local rpcByName: { [string]: EndpointDef } = {}

	for _, key in keys do
		local rawValue = rawSpec[key]
		assert(byRef[rawValue] == nil, `Net.define: endpoint reused under '{key}'`)
		local entry = endpointSpecs[rawValue]
		assert(entry ~= nil, `Net.define: invalid '{key}'`)

		local kind = entry.kind
		local customName = entry.name
		local name = if type(customName) == "string" and #customName > 0 then customName else key
		assert(
			name ~= RPC_REQ_REMOTE and name ~= RPC_RES_REMOTE and not seenNames[name],
			`Net.define: duplicate or reserved '{name}'`
		)
		seenNames[name] = true

		local schemaValue: unknown = entry.schema
		assert(
			type(schemaValue) == "table" and type((schemaValue :: { [string]: unknown }).check) == "function",
			`Net.define: '{name}' requires schema`
		)

		if entry.unreliable and entry.maxBytes ~= nil then
			local maxBytes = entry.maxBytes
			assert(
				Runtime.isFiniteNonNegative(maxBytes) and (maxBytes :: number) <= MAX_UNRELIABLE_BYTES,
				`Net.define: '{name}' maxBytes > {MAX_UNRELIABLE_BYTES}`
			)
		end

		if kind == "rpc" then
			local respValue: unknown = entry.response
			assert(
				type(respValue) == "table" and type((respValue :: { [string]: unknown }).check) == "function",
				`Net.define: '{name}' requires response schema`
			)
		end

		local rate = if kind ~= "s2c" then validateRateSpec(entry.rate, name) else nil
		local timeout: number? = if type(entry.timeout) == "number" then entry.timeout else nil

		local def: EndpointDef = {
			name = name,
			kind = kind,
			schema = entry.schema,
			response = entry.response,
			timeout = timeout,
			rate = rate,
			unreliable = entry.unreliable,
			ordered = entry.ordered,
			inFlight = entry.inFlight,
		}

		table.insert(defs, def)
		byRef[rawValue] = def
		if kind == "rpc" then
			rpcByName[name] = def
		end
	end

	local compiled: CompiledContract = {
		defs = defs,
		byRef = byRef,
		rpcByName = rpcByName,
	}

	return table.freeze({
		endpoints = spec,
		mountServer = function(options: ServerOptions?): ServerHandle
			return mountServer(compiled, options)
		end,
		mountClient = function(options: ClientOptions?): ClientHandle
			return mountClient(compiled, options)
		end,
	})
end

return table.freeze(Net)
