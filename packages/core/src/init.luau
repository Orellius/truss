--!strict

-- Public entrypoint for `truss` (packages/core).
-- Internal `Runtime` helpers are intentionally excluded from this export.

local App = require("@self/App")
local Atom = require("@self/Atom")
local Net = require("@self/Net")
local RateLimit = require("@self/RateLimit")
local Schema = require("@self/Schema")
local Scope = require("@self/Scope")
local Signal = require("@self/Signal")

export type Scope = Scope.Scope
export type Connection = Signal.Connection
export type Signal<Args...> = Signal.Signal<Args...>
export type Atom<T> = Atom.Atom<T>
export type RateLimit<K> = RateLimit.RateLimit<K>
export type Schema<T> = Schema.Schema<T>
export type Infer<S> = Schema.Infer<S>
export type ErrorCode = Net.ErrorCode
export type RpcResult<T> = Net.RpcResult<T>
export type RejectEntry = Net.RejectEntry
export type ServerHandle = Net.ServerHandle
export type ClientHandle = Net.ClientHandle
export type Contract<Endpoints> = Net.Contract<Endpoints>
export type AppState = App.AppState
export type Service = App.Service
export type App = App.App

return table.freeze({
	VERSION = "0.1.0",
	Scope = Scope,
	Signal = Signal,
	Atom = Atom,
	RateLimit = RateLimit,
	Schema = Schema,
	Net = Net,
	App = App,
})
