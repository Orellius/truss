--!strict

-- Public entrypoint for `truss-test` (packages/test).

local FakeClock = require("@self/FakeClock")
local MockPlayers = require("@self/MockPlayers")
local MockTransport = require("@self/MockTransport")
local fuzzEndpoint = require("@self/fuzzEndpoint")

export type FakeClock = FakeClock.FakeClock
export type MockPlayers = MockPlayers.MockPlayers
export type MockTransport = MockTransport.MockTransport
export type FuzzHarness = fuzzEndpoint.FuzzHarness

return table.freeze({
	VERSION = "0.1.0",
	FakeClock = FakeClock,
	MockPlayers = MockPlayers,
	MockTransport = MockTransport,
	fuzzEndpoint = fuzzEndpoint,
})
