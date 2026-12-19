--!strict

-- Explicit Composition Root lifecycle helper for plain Luau ModuleScript
-- services. Runs synchronous `init` sequentially (throwing with traceback on
-- yield or error), invokes `onReady` hooks and `bindToClose`, spawns `start`
-- concurrently, tracks per-player scopes, and runs async `stop` in LIFO order
-- within a bounded shutdown budget (default 25 seconds).

local Runtime = require("./Runtime")
local Scope = require("./Scope")

export type AppState = "idle" | "starting" | "started" | "stopped"
export type PlayersLike = Runtime.PlayersLike
export type PlayerCallback = (player: Player, playerScope: Scope.Scope) -> ()

export type Service = {
	read init: ((scope: Scope.Scope) -> ())?,
	read start: ((scope: Scope.Scope) -> ())?,
	read stop: (() -> ())?,
}

export type AppOptions = {
	read clock: (() -> number)?,
	read after: Runtime.AfterFn?,
	read players: PlayersLike?,
	read stopTimeout: number?,
	read onError: Runtime.ErrorHandler?,
	read bindToClose: ((callback: () -> ()) -> ())?,
}

type ServiceEntry = {
	read name: string,
	read service: Service,
}

type PlayerHookEntry = {
	read callback: PlayerCallback,
	active: boolean,
}

type PlayerEntry = {
	read scope: Scope.Scope,
	read invoked: { [PlayerHookEntry]: boolean },
}

type StopStatus = "running" | "done" | "timed_out"

local DEFAULT_STOP_TIMEOUT_SECONDS = 25

local function runServiceStop(
	name: string,
	stopFn: () -> (),
	remainingSeconds: number,
	afterFn: Runtime.AfterFn,
	onError: Runtime.ErrorHandler
): boolean
	local status: StopStatus = "running"
	local waiter: thread? = nil
	local cancelTimer: (() -> ())? = nil
	local worker: thread? = nil

	local function finish(nextStatus: StopStatus)
		if status ~= "running" then
			return
		end
		status = nextStatus
		local waitingThread = waiter
		waiter = nil
		if waitingThread ~= nil then
			Runtime.resumeThread(waitingThread, onError)
		end
	end

	worker = Runtime.spawnThread(function()
		local ok, err = pcall(stopFn)
		if not ok then
			onError(`App: stop failed in '{name}': {err}`)
		end
		Runtime.callOptional(cancelTimer)
		finish("done")
	end, onError)

	if status == "running" and worker ~= nil then
		local activeWorker = worker
		cancelTimer = afterFn(math.max(0, remainingSeconds), function()
			if status ~= "running" then
				return
			end
			Runtime.cancelThread(activeWorker)
			onError(`App: stop timed out in '{name}'`)
			finish("timed_out")
		end)

		if status == "running" then
			waiter = coroutine.running()
			coroutine.yield()
		end
	end

	return status ~= "timed_out"
end

local function cleanPlayerEntry(playerScopes: { [Player]: PlayerEntry }, player: Player)
	local entry = playerScopes[player]
	if entry == nil then
		return
	end
	playerScopes[player] = nil
	entry.scope:clean()
end

type AppFields = {
	read scope: Scope.Scope,
	_clock: () -> number,
	_after: Runtime.AfterFn,
	_onError: Runtime.ErrorHandler,
	_bindToClose: ((callback: () -> ()) -> ())?,
	_players: PlayersLike?,
	_playersWired: boolean,
	_stopTimeout: number,
	_state: AppState,
	_startedCount: number,
	_removalSeq: number,
	_entries: { ServiceEntry },
	_names: { [string]: boolean },
	_readyHooks: { () -> () },
	_playerHooks: { PlayerHookEntry },
	_playerScopes: { [Player]: PlayerEntry },
}

local App = {}
App.__index = App

export type App = typeof(setmetatable({} :: AppFields, App))

-- Creates a new App lifecycle coordinator.
function App.new(options: AppOptions?): App
	local config: AppOptions = options or {}
	return setmetatable({
		scope = Scope.new(),
		_clock = config.clock or os.clock,
		_after = config.after or Runtime.scheduleAfter,
		_onError = config.onError or Runtime.warnError,
		_bindToClose = config.bindToClose,
		_players = config.players,
		_playersWired = false,
		_stopTimeout = config.stopTimeout or DEFAULT_STOP_TIMEOUT_SECONDS,
		_state = "idle" :: AppState,
		_startedCount = 0,
		_removalSeq = 0,
		_entries = {} :: { ServiceEntry },
		_names = {} :: { [string]: boolean },
		_readyHooks = {} :: { () -> () },
		_playerHooks = {} :: { PlayerHookEntry },
		_playerScopes = {} :: { [Player]: PlayerEntry },
	}, App)
end

-- Returns the current lifecycle state.
function App.getState(self: App): AppState
	return self._state
end

function App._abort(self: App, reason: unknown)
	self._state = "stopped"
	self.scope:clean()
	error(reason, 3)
end

function App._getOrCreatePlayerEntry(self: App, player: Player): PlayerEntry
	local existing = self._playerScopes[player]
	if existing ~= nil then
		return existing
	end
	local created: PlayerEntry = {
		scope = Scope.new(),
		invoked = {} :: { [PlayerHookEntry]: boolean },
	}
	self._playerScopes[player] = created
	return created
end

function App._invokePlayerHook(self: App, hook: PlayerHookEntry, player: Player, entry: PlayerEntry)
	if not hook.active or entry.scope:isDead() or entry.invoked[hook] then
		return
	end
	entry.invoked[hook] = true
	-- Intentionally not added to `entry.scope` so a yielding handler can
	-- resume and observe `playerScope:isDead()` after PlayerRemoving.
	Runtime.spawnThread(function()
		hook.callback(player, entry.scope)
	end, self._onError)
end

function App._ensurePlayers(self: App): PlayersLike
	if self._players == nil then
		local service = Runtime.getPlayersService()
		assert(service ~= nil, "App: players option required outside Roblox")
		self._players = service
	end

	local players = self._players :: PlayersLike
	if self._playersWired then
		return players
	end
	self._playersWired = true

	local function onPlayerAdded(player: Player)
		if self._state == "stopped" then
			return
		end
		local entry = self:_getOrCreatePlayerEntry(player)
		for _, hook in table.clone(self._playerHooks) do
			self:_invokePlayerHook(hook, player, entry)
		end
	end

	local function onPlayerRemoving(player: Player)
		self._removalSeq += 1
		cleanPlayerEntry(self._playerScopes, player)
	end

	self.scope:add(Runtime.onPlayerAdded(players, onPlayerAdded))
	self.scope:add(Runtime.onPlayerRemoving(players, onPlayerRemoving))

	self.scope:add(function()
		local firstError: unknown = nil
		for player in table.clone(self._playerScopes) do
			local ok, err = pcall(cleanPlayerEntry, self._playerScopes, player)
			if not ok and firstError == nil then
				firstError = err
			end
		end
		if firstError ~= nil then
			error(tostring(firstError), 2)
		end
	end)

	return players
end

-- Registers a pre-constructed service before `start()`. Throws on duplicate name.
function App.add(self: App, name: string, service: Service): App
	assert(self._state == "idle" and not self._names[name], `App: cannot add '{name}'`)
	self._names[name] = true
	table.insert(self._entries, { name = name, service = service })
	return self
end

-- Registers a callback executed after all `init` functions succeed and before
-- any `start` function runs (typically used to call `server:publish()`).
function App.onReady(self: App, callback: () -> ()): App
	assert(self._state == "idle", "App: cannot register onReady after start")
	table.insert(self._readyHooks, callback)
	return self
end

-- Subscribes to PlayerAdded, invokes `callback` for currently connected players,
-- and cleans each player's scope on PlayerRemoving. Returns an idempotent
-- unsubscribe function tied to this registration (safe for duplicate functions).
function App.onPlayer(self: App, callback: PlayerCallback): () -> ()
	if self._state == "stopped" then
		return Runtime.noop
	end

	local players = self:_ensurePlayers()
	local hook: PlayerHookEntry = { callback = callback, active = true }
	table.insert(self._playerHooks, hook)

	local snapshot = Runtime.getPlayers(players)
	local lastRemovalSeq = self._removalSeq
	local livePlayers = snapshot

	for _, player in snapshot do
		if self._state == "stopped" or not hook.active then
			break
		end
		-- Only re-query `GetPlayers()` if a removal occurred during iteration.
		if self._removalSeq ~= lastRemovalSeq then
			lastRemovalSeq = self._removalSeq
			livePlayers = Runtime.getPlayers(players)
		end
		if table.find(livePlayers, player) ~= nil then
			local entry = self:_getOrCreatePlayerEntry(player)
			self:_invokePlayerHook(hook, player, entry)
		end
	end

	return function()
		if not hook.active then
			return
		end
		hook.active = false
		Runtime.removeValue(self._playerHooks, hook)
		for _, entry in self._playerScopes do
			entry.invoked[hook] = nil
		end
	end
end

-- Runs `init` synchronously in registration order, then `onReady` hooks, then
-- `bindToClose`, then spawns `start` for every registered service.
function App.start(self: App)
	assert(self._state == "idle", "App: start already called")
	self._state = "starting"

	for _, entry in self._entries do
		if self._state ~= "starting" then
			return
		end
		local initFn = entry.service.init
		if initFn ~= nil then
			local thread = coroutine.create(initFn)
			local ok, err = coroutine.resume(thread, self.scope)
			if not ok or coroutine.status(thread) ~= "dead" then
				local traceback = debug.traceback(thread)
				Runtime.cancelThread(thread)
				local kind = if ok then "yielded" else `failed: {err}`
				self:_abort(`App: init {kind} in '{entry.name}'\n{traceback}`)
			end
		end
	end

	for _, readyHook in table.clone(self._readyHooks) do
		if self._state ~= "starting" then
			return
		end
		local ok, err = pcall(readyHook)
		if not ok then
			self:_abort(err)
		end
	end

	if self._state ~= "starting" then
		return
	end

	local bindToClose = self._bindToClose
	if bindToClose ~= nil then
		local ok, err = pcall(bindToClose, function()
			self:stop()
		end)
		if not ok then
			self:_abort(err)
		end
	end

	if self._state ~= "starting" then
		return
	end
	self._state = "started"

	for index, entry in self._entries do
		if self._state ~= "started" then
			return
		end
		self._startedCount = index
		local startFn = entry.service.start
		if startFn ~= nil then
			self.scope:add(Runtime.spawnThread(function()
				startFn(self.scope)
			end, self._onError))
		end
	end
end

-- Stops started services in reverse order (LIFO) within the shared shutdown
-- budget, then cleans `app.scope` (including all active player scopes).
function App.stop(self: App)
	if self._state == "stopped" then
		return
	end
	local startedCount = self._startedCount
	self._state = "stopped"

	local deadline = self._clock() + self._stopTimeout
	for index = startedCount, 1, -1 do
		local entry = self._entries[index]
		local stopFn = entry.service.stop
		if stopFn ~= nil then
			local remaining = deadline - self._clock()
			if remaining <= 0 then
				self._onError(`App: stop budget exhausted before '{entry.name}'`)
				break
			end
			if not runServiceStop(entry.name, stopFn, remaining, self._after, self._onError) then
				break
			end
		end
	end

	self.scope:clean()
end

return table.freeze(App)
