--!strict

-- Public entrypoint for `truss-replay` (packages/replay).

local Probe = require("@self/Probe")
local Runner = require("@self/Runner")
local Tape = require("@self/Tape")

export type HashOptions = Probe.HashOptions
export type DiffKind = Probe.DiffKind
export type FieldDiff = Probe.FieldDiff
export type DiffOptions = Probe.DiffOptions
export type ProbeKind = Probe.ProbeKind
export type ProbeEvent = Probe.ProbeEvent
export type SnapshotMeta = Probe.SnapshotMeta
export type ProbeOptions = Probe.ProbeOptions
export type WrapIngressOptions<P> = Probe.WrapIngressOptions<P>
export type RollbackSource<S> = Probe.RollbackSource<S>
export type PayloadEncoder = Probe.PayloadEncoder
export type Probe = Probe.Probe

export type TapeRecord = Tape.TapeRecord
export type TapeRecordInput = Tape.TapeRecordInput
export type TapeData = Tape.TapeData
export type TapeInput = Tape.TapeInput
export type RecorderOptions = Tape.RecorderOptions
export type DecodeOptions = Tape.DecodeOptions
export type Recorder = Tape.Recorder

export type TapeSource = Runner.TapeSource
export type ReplayDriver = Runner.ReplayDriver
export type ExpectedStateSource = Runner.ExpectedStateSource
export type ReplayOptions = Runner.ReplayOptions
export type ReplayMismatch = Runner.ReplayMismatch
export type ReplayResult = Runner.ReplayResult
export type ShrinkOptions = Runner.ShrinkOptions
export type ShrinkResult = Runner.ShrinkResult

return table.freeze({
	VERSION = "0.3.0",
	Probe = Probe,
	Tape = Tape,
	Runner = Runner,
})
