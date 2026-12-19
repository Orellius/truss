--!strict

-- Deferred-safe, typed in-process event primitive with free-thread recycling.
-- Does not depend on `Workspace.SignalBehavior = Immediate`.

local Runtime = require("./Runtime")

type AnySignal = {
	_removeConnection: (self: AnySignal, connection: Connection) -> (),
}

type ConnectionFields = {
	Connected: boolean,
	_signal: AnySignal?,
	_handler: unknown,
}

local Connection = {}
Connection.__index = Connection

export type Connection = typeof(setmetatable({} :: ConnectionFields, Connection))

-- Disconnects this listener. Safe to call more than once.
function Connection.Disconnect(self: Connection)
	if not self.Connected then
		return
	end
	self.Connected = false
	self._handler = nil
	local owner = self._signal
	self._signal = nil
	if owner ~= nil then
		owner:_removeConnection(self)
	end
end

-- Shared immutable sentinel returned when connecting to a destroyed signal.
local deadFields: ConnectionFields = {
	Connected = false,
	_signal = nil,
	_handler = nil,
}
local DEAD_CONNECTION: Connection = setmetatable(deadFields, Connection)
table.freeze(deadFields :: { [string]: unknown })

-- Single recycled coroutine used to run non-yielding listeners without
-- allocating a fresh thread on every `fire()` call.
local freeRunnerThread: thread? = nil

local function invokeInFreeThread<Args...>(handler: (Args...) -> (), ...: Args...)
	local acquired = freeRunnerThread
	freeRunnerThread = nil
	handler(...)
	freeRunnerThread = acquired
end

local function runnerLoop()
	while true do
		invokeInFreeThread(coroutine.yield())
	end
end

local function dispatch<Args...>(handler: (Args...) -> (), ...: Args...)
	local activeThread: thread
	local cached = freeRunnerThread
	if cached ~= nil and coroutine.status(cached) == "suspended" then
		activeThread = cached
	else
		local created = coroutine.create(runnerLoop)
		coroutine.resume(created)
		activeThread = created
	end
	freeRunnerThread = activeThread
	Runtime.resumeThread(activeThread, nil, handler, ...)
end

type SignalFields<Args...> = {
	_dead: boolean,
	_connections: { Connection },
	_type: ((Args...) -> ())?,
}

local Signal = {}
Signal.__index = Signal

export type Signal<Args...> = typeof(setmetatable({} :: SignalFields<Args...>, Signal))

-- Creates a new Signal instance.
function Signal.new<Args...>(): Signal<Args...>
	return setmetatable({
		_dead = false,
		_connections = {} :: { Connection },
		_type = nil :: ((Args...) -> ())?,
	}, Signal)
end

function Signal._removeConnection<Args...>(self: Signal<Args...>, connection: Connection)
	Runtime.removeValue(self._connections, connection)
end

-- Subscribes `handler` to future emissions and returns its Connection.
function Signal.connect<Args...>(self: Signal<Args...>, handler: (Args...) -> ()): Connection
	if self._dead then
		return DEAD_CONNECTION
	end
	local fields: ConnectionFields = {
		Connected = true,
		_signal = self :: AnySignal,
		_handler = handler :: unknown,
	}
	local connection: Connection = setmetatable(fields, Connection)
	table.insert(self._connections, connection)
	return connection
end

-- Subscribes `handler` for a single emission, then disconnects before calling it.
function Signal.once<Args...>(self: Signal<Args...>, handler: (Args...) -> ()): Connection
	local connection: Connection
	connection = self:connect(function(...: Args...)
		connection:Disconnect()
		handler(...)
	end)
	return connection
end

-- Yields the current coroutine until the next emission and returns its arguments.
function Signal.wait<Args...>(self: Signal<Args...>): Args...
	assert(not self._dead, "Signal: cannot wait on destroyed signal")
	local waitingThread = coroutine.running()
	self:once(function(...: Args...)
		Runtime.resumeThread(waitingThread, nil, ...)
	end)
	return coroutine.yield()
end

-- Fires the signal to a snapshot of currently connected listeners.
function Signal.fire<Args...>(self: Signal<Args...>, ...: Args...)
	if self._dead or #self._connections == 0 then
		return
	end
	for _, connection in table.clone(self._connections) do
		if connection.Connected then
			local handler = connection._handler :: (Args...) -> ()
			dispatch(handler, ...)
		end
	end
end

-- Marks the signal destroyed and disconnects all active listeners.
function Signal.destroy<Args...>(self: Signal<Args...>)
	if self._dead then
		return
	end
	self._dead = true
	for _, connection in self._connections do
		connection.Connected = false
		connection._handler = nil
		connection._signal = nil
	end
	table.clear(self._connections)
end

return table.freeze(Signal)
