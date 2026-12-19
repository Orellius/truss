--!strict

-- Public entrypoint for `truss-sim` (packages/sim).

local Effects = require("@self/Effects")
local Sim = require("@self/Sim")
local State = require("@self/State")

export type MockAttributeStore = State.MockAttributeStore
export type AttributeStore = State.AttributeStore
export type FieldKind = State.FieldKind
export type FieldSpec<T> = State.FieldSpec<T>
export type FieldLayout = State.FieldLayout
export type StateOptions = State.StateOptions
export type StateSchema<Fields> = State.StateSchema<Fields>
export type StateView<Fields> = State.StateView<Fields>
export type FieldAccessor<T> = State.FieldAccessor<T>
export type BoundFieldAccessor<T> = State.BoundFieldAccessor<T>
export type InferState<Fields> = State.InferState<Fields>
export type PartialState<Fields> = State.PartialState<Fields>
export type StateAccessors<Target, Fields> = State.StateAccessors<Target, Fields>

export type EffectUndo = Effects.EffectUndo
export type EffectPlay = Effects.EffectPlay
export type EffectOptions = Effects.EffectOptions
export type Effects = Effects.Effects

export type ConnectionLike = Sim.ConnectionLike
export type Connection = Sim.Connection
export type SignalLike<Args...> = Sim.SignalLike<Args...>
export type Destroyable = Sim.Destroyable
export type MockRunServiceLike = Sim.MockRunServiceLike
export type RunServiceLike = Sim.RunServiceLike
export type SimStepCallback = Sim.SimStepCallback
export type RollbackCallback = Sim.RollbackCallback
export type SimOptions = Sim.SimOptions
export type Sim = Sim.Sim

return table.freeze({
	VERSION = "0.2.0",
	State = State,
	Effects = Effects,
	Sim = Sim,
})
