--!strict

local roblox = require("@lune/roblox")
local Truss = require("@truss")
local TrussReplay = require("@truss-replay")
local TrussSim = require("@truss-sim")
local TrussTest = require("@truss-test")

local Net = Truss.Net
local Schema = Truss.Schema
local Scope = Truss.Scope
local Sim = TrussSim.Sim
local FakeClock = TrussTest.FakeClock
local MockPlayers = TrussTest.MockPlayers
local MockTransport = TrussTest.MockTransport

local Probe = TrussReplay.Probe
local Tape = TrussReplay.Tape
local Runner = TrussReplay.Runner

local function expectThrows(fn: () -> (), pattern: string?)
	local ok, err = pcall(fn)
	assert(not ok, "expected function to throw")
	if pattern ~= nil then
		assert(string.find(tostring(err), pattern, 1, true) ~= nil, `expected error containing '{pattern}', got: {err}`)
	end
end

local function makeMockSignal()
	local listeners: { { fn: (...any) -> (), active: boolean } } = {}
	local sig: any = {}
	function sig:Connect(fn: (...any) -> ())
		local entry = { fn = fn, active = true }
		table.insert(listeners, entry)
		local conn: any = {}
		function conn:Disconnect()
			entry.active = false
		end
		return conn
	end
	function sig.fire(...: any)
		for _, entry in table.clone(listeners) do
			if entry.active then
				entry.fn(...)
			end
		end
	end
	function sig.activeCount(): number
		local count = 0
		for _, entry in listeners do
			if entry.active then
				count += 1
			end
		end
		return count
	end
	return sig
end

local function makeMockRunService()
	local rollback = makeMockSignal()
	local postSim = makeMockSignal()
	local preRender = makeMockSignal()
	local rs: any = {
		Rollback = rollback,
		PostSimulation = postSim,
		PreRender = preRender,
	}
	function rs:BindToSimulation(_fn: (number) -> ())
		local conn: any = {}
		function conn:Disconnect() end
		return conn
	end
	function rs:IsResimulating(): boolean
		return false
	end
	function rs:IsClient(): boolean
		return true
	end
	return rs
end

local function encodeAction(kind: string, amount: number): buffer
	local buf = buffer.create(1 + #kind + 4)
	buffer.writeu8(buf, 0, #kind)
	buffer.writestring(buf, 1, kind)
	buffer.writei32(buf, 1 + #kind, amount)
	return buf
end

local function decodeAction(buf: buffer): (string, number)
	local len = buffer.readu8(buf, 0)
	local kind = buffer.readstring(buf, 1, len)
	local amount = buffer.readi32(buf, 1 + len)
	return kind, amount
end

local function makeEconomyDriver(buggyTradeTick: number?, allowDoubleBuy: boolean?)
	local state = {
		tick = 0,
		players = {
			[1] = { x = 0, coins = 100, gems = 0, swords = 0 },
			[2] = { x = 0, coins = 100, gems = 0, swords = 0 },
			[3] = { x = 0, coins = 100, gems = 0, swords = 0 },
		},
		flags = {
			doubleSpent = false,
		},
	}

	local driver: TrussReplay.ReplayDriver = {
		reset = function(_seed: number, _tickRate: number)
			state.tick = 0
			state.flags.doubleSpent = false
			for i = 1, 3 do
				state.players[i] = { x = 0, coins = 100, gems = 0, swords = 0 }
			end
		end,
		apply = function(record: TrussReplay.TapeRecord)
			local p = state.players[record.playerIndex]
			if record.event == "move" then
				local _, dx = decodeAction(record.payload)
				p.x += dx
			elseif record.event == "mine" then
				local _, amt = decodeAction(record.payload)
				p.coins += amt
			elseif record.event == "trade" then
				local _, cost = decodeAction(record.payload)
				if p.coins >= cost then
					p.coins -= cost
					p.gems += 1
					if buggyTradeTick ~= nil and record.tick == buggyTradeTick then
						p.gems += 1
					end
				end
			elseif record.event == "buy_sword" then
				local _, cost = decodeAction(record.payload)
				if allowDoubleBuy then
					if p.coins >= 0 then
						p.coins -= cost
						p.swords += 1
						if p.coins < 0 then
							state.flags.doubleSpent = true
						end
					end
				elseif p.coins >= cost then
					p.coins -= cost
					p.swords += 1
				end
			end
		end,
		stepTick = function(tick: number)
			state.tick = tick
		end,
		getState = function(): unknown
			return state
		end,
	}

	return driver, state
end

return function(test: (string, () -> ()) -> ())
	test("init exports VERSION and public modules", function()
		assert(TrussReplay.VERSION == "0.3.0")
		assert(TrussReplay.Probe and TrussReplay.Tape and TrussReplay.Runner)
	end)

	test(
		"Probe.hash is deterministic across key orders, special floats, Vector3, CFrame, buffer, and shared DAGs",
		function()
			local bufA = buffer.fromstring("ab\0\255")
			local bufB = buffer.fromstring("ab\0\255")
			local vec = roblox.Vector3.new(1, -2.5, 3) :: any
			local cf = roblox.CFrame.new(4, 5, 6) :: any
			local sharedLeaf = { tag = "leaf", count = 3 }

			local state1 = {
				z = "hello",
				a = 42,
				nested = { b = true, a = false, [1] = "first", [2] = "second" },
				vec = vec,
				cf = cf,
				raw = bufA,
				left = sharedLeaf,
				right = sharedLeaf,
				nanVal = 0 / 0,
			}
			local state2 = {
				nanVal = -math.sqrt(-1),
				right = { count = 3, tag = "leaf" },
				left = { count = 3, tag = "leaf" },
				raw = bufB,
				cf = roblox.CFrame.new(4, 5, 6) :: any,
				vec = roblox.Vector3.new(1, -2.5, 3) :: any,
				nested = { [2] = "second", [1] = "first", a = false, b = true },
				a = 42,
				z = "hello",
			}

			assert(Probe.hash(state1) == Probe.hash(state2), "hashes must match regardless of key order")
			assert(#Probe.diff(state1, state2) == 0, "equal states must yield zero diffs")

			-- Distinguishes -0 vs +0, NaN vs 0, and length-prefixed strings.
			assert(Probe.hash(-0) ~= Probe.hash(0), "-0 and +0 must hash distinctly")
			assert(Probe.hash(0 / 0) ~= Probe.hash(0), "NaN must hash distinctly from 0")
			assert(Probe.hash(0 / 0) ~= Probe.hash(math.huge), "NaN must hash distinctly from inf")
			assert(Probe.hash({ "ab", "c" }) ~= Probe.hash({ "a", "bc" }), "length prefixes prevent concat collision")
			assert(Probe.hash("") ~= Probe.hash(buffer.create(0)), "string and buffer tags must differ")

			-- Fails closed on rejectNaN, cycles, maxDepth, and unsupported types/keys.
			expectThrows(function()
				Probe.hash({ x = 0 / 0 }, { rejectNaN = true })
			end, "NaN")

			local cyclic: any = {}
			cyclic.self = cyclic
			expectThrows(function()
				Probe.hash(cyclic)
			end, "cyclic")

			expectThrows(function()
				Probe.hash({ a = { b = { c = 1 } } }, { maxDepth = 2 })
			end, "maxDepth")

			expectThrows(function()
				Probe.hash({ fn = function() end })
			end, "unsupported")

			local badKeyTbl: any = {}
			badKeyTbl[{}] = 1
			expectThrows(function()
				Probe.hash(badKeyTbl)
			end, "bad key")

			-- Signed-zero table keys compare equal and hash identically, while signed-zero values stay distinct.
			local negZeroKey: { [number]: number } = { [-0] = 1 }
			assert(Probe.hash(negZeroKey) == Probe.hash({ [0] = 1 }), "-0 and +0 keys must hash identically")
			assert(#Probe.diff(negZeroKey, { [0] = 1 }) == 0, "-0 and +0 keys must produce zero diffs")
		end
	)

	test("Probe.diff reports exact added, removed, changed dotted paths and special values", function()
		local expected = {
			keep = 1,
			removeMe = "bye",
			zero = 0,
			nanVal = 0 / 0,
			raw = buffer.fromstring("abc"),
			nested = { hp = 100, items = { "sword", "shield" } },
			vec = roblox.Vector3.new(1, 2, 3),
		}
		local actual = {
			keep = 1,
			addMe = true,
			zero = -0,
			nanVal = 0 / 0,
			raw = buffer.fromstring("abd"),
			nested = { hp = 75, items = { "sword", "axe" } },
			vec = roblox.Vector3.new(1, 2, 4),
		}

		local diffs = Probe.diff(expected, actual)
		local byPath: { [string]: TrussReplay.FieldDiff } = {}
		for _, d in diffs do
			byPath[d.path] = d
		end

		assert(#diffs == 7, `expected 7 diffs, got {#diffs}`)
		assert(byPath["addMe"].kind == "added" and byPath["addMe"].actual == true)
		assert(byPath["removeMe"].kind == "removed" and byPath["removeMe"].expected == "bye")
		assert(byPath["zero"].kind == "changed")
		assert(byPath["raw"].kind == "changed")
		assert(
			byPath["nested.hp"].kind == "changed"
				and byPath["nested.hp"].expected == 100
				and byPath["nested.hp"].actual == 75
		)
		assert(byPath["nested.items.2"].kind == "changed" and byPath["nested.items.2"].actual == "axe")
		assert(byPath["vec"].kind == "changed")
		assert(byPath["nanVal"] == nil, "canonical NaN vs NaN must not report a diff")

		-- Root primitive diff and maxDiffs cap.
		local rootDiff = Probe.diff(1, 2)
		assert(#rootDiff == 1 and rootDiff[1].path == "<root>" and rootDiff[1].kind == "changed")
		assert(#Probe.diff(expected, actual, { maxDiffs = 2 }) == 2)

		-- Vector3/CFrame -0 vs +0 and canonical NaN behavior, plus explicit nil baseline.
		assert(#Probe.diff(roblox.Vector3.new(0, 1, 2), roblox.Vector3.new(-0, 1, 2)) == 1)
		assert(#Probe.diff(roblox.CFrame.new(0, 1, 2), roblox.CFrame.new(-0, 1, 2)) == 1)
		assert(#Probe.diff(roblox.Vector3.new(0 / 0, 1, 2), roblox.Vector3.new(0 / 0, 1, 2)) == 0)
		expectThrows(function()
			Probe.diff(roblox.Vector3.new(0 / 0, 1, 2), roblox.Vector3.new(0, 1, 2), { rejectNaN = true })
		end, "NaN")
		local snapProbe = Probe.new()
		snapProbe:snapshot({ hp = 1 })
		local explicitNilBase = snapProbe:snapshot({ hp = 1 }, { baseline = nil, hasBaseline = true })
		assert(explicitNilBase.diffs ~= nil and explicitNilBase.diffs[1].path == "<root>")
	end)

	test("Probe.new observes Net ingress, Sim rollbacks, and Scope cleanup", function()
		local clock = FakeClock.new(1)
		local players = MockPlayers.new()
		local transport = MockTransport.new()
		local p1 = players:add("Alice", 101)
		local p2 = players:add("Bob", 202)
		local playerIdx = { [p1] = 1, [p2] = 2 }

		local worldState = { coins = { [1] = 50, [2] = 50 }, tick = 1 }
		local rs = makeMockRunService()
		local sim = Sim.new({ runService = rs, initialTime = 0 })

		local errors: { string } = {}
		local events: { TrussReplay.ProbeEvent } = {}
		local probe = Probe.new({
			getState = function()
				return worldState
			end,
			onError = function(msg)
				table.insert(errors, msg)
			end,
		})

		local unsub1 = probe:subscribe(function(ev)
			table.insert(events, ev)
		end)
		probe:subscribe(function()
			error("listener-boom")
		end)

		local recorder = Tape.Recorder.new({ seed = 7, tickRate = 60 })
		probe:attachRecorder(recorder, function(ep, raw)
			if ep == "buy" then
				return encodeAction("buy", (raw :: { cost: number }).cost)
			end
			return encodeAction("earn", (raw :: { amt: number }).amt)
		end)
		probe:attachRollback(sim, function()
			return worldState
		end)

		local Contract = Net.define({
			earn = Net.c2s({
				schema = Schema.struct({ amt = Schema.int(1, 100) }),
				rate = { burst = 10, perSec = 10 },
			}),
			buy = Net.rpc({
				schema = Schema.struct({ cost = Schema.int(1, 50) }),
				response = Schema.struct({ left = Schema.int(0, 1000) }),
				rate = { burst = 10, perSec = 10 },
			}),
		})
		local server = Contract.mountServer({ transport = transport, players = players, clock = clock.now })
		server:on(
			Contract.endpoints.earn,
			probe:wrapIngress("earn", function(player, data: { read amt: number })
				local idx = playerIdx[player]
				worldState.coins[idx] += data.amt
			end, {
				getPlayerIndex = function(player)
					return playerIdx[player]
				end,
				getTick = function()
					return worldState.tick
				end,
			})
		)
		server:handle(
			Contract.endpoints.buy,
			probe:wrapIngress("buy", function(player, req: { read cost: number })
				local idx = playerIdx[player]
				worldState.coins[idx] -= req.cost
				return { left = worldState.coins[idx] }
			end, {
				getPlayerIndex = function(player)
					return playerIdx[player]
				end,
				getTick = function()
					return worldState.tick
				end,
			})
		)
		server:publish()

		local c1 = Contract.mountClient({ transport = transport:clientFor(p1) })
		c1:fire(Contract.endpoints.earn, { amt = 25 })
		worldState.tick = 2
		local c2 = Contract.mountClient({ transport = transport:clientFor(p2) })
		c2:fire(Contract.endpoints.earn, { amt = 10 })
		local rpcRes = c1:call(Contract.endpoints.buy, { cost = 15 })
		assert(
			rpcRes.ok and rpcRes.data ~= nil and rpcRes.data.left == 60,
			"wrapIngress must preserve Net.rpc return value"
		)

		assert(recorder:recordCount() == 3)
		assert(#events == 3 and events[1].kind == "ingress" and events[3].endpoint == "buy")
		local ev2d = assert(events[2].diffs, "expected ingress diffs")
		assert(#ev2d == 2) -- coins.2 and tick changed
		assert(#errors == 3)

		-- Trigger rollback via Sim; Probe emits rollback checksum + field diffs from mutated state.
		worldState.coins[1] = 999
		rs.Rollback.fire(0)
		assert(#events == 4 and events[4].kind == "rollback" and events[4].simTime == 0)
		local ev4d = assert(events[4].diffs, "expected rollback diffs")
		assert(ev4d[1].path == "coins.1")

		-- Scope destroys Probe and disconnects Sim rollback hook cleanly.
		local scope = Scope.new()
		scope:add(probe)
		unsub1()
		scope:clean()
		rs.Rollback.fire(0)
		assert(#events == 4, "Probe must not emit after Scope:clean()")

		server:destroy()
		c1:destroy()
		c2:destroy()
		sim:destroy()
		assert(rs.Rollback.activeCount() == 0, "Sim:destroy must release underlying signal")
	end)

	test("Tape encodes, grows, round-trips raw binary payloads, and fails closed on corrupt buffers", function()
		-- Empty tape round-trip = 24 bytes header.
		local emptyRec = Tape.Recorder.new({ seed = 123, tickRate = 30 })
		local emptyBuf = emptyRec:finish()
		assert(buffer.len(emptyBuf) == Tape.HEADER_SIZE)
		local emptyDecoded = Tape.decode(emptyBuf)
		assert(emptyDecoded.version == 1 and emptyDecoded.seed == 123 and emptyDecoded.tickRate == 30)
		assert(#emptyDecoded.events == 0 and #emptyDecoded.records == 0)
		expectThrows(function()
			emptyRec:append(1, 0, "late")
		end, "finished")

		-- Growth beyond small initialCapacity and binary payloads with NUL bytes.
		local rec = Tape.Recorder.new({ seed = 99, tickRate = 60, initialCapacity = 16 })
		for i = 1, 40 do
			local payload = if i % 2 == 0 and i < 40 then buffer.fromstring(`\0\1\127\128\255{i}`) else nil
			rec:append(i, (i % 3) + 1, if i % 3 == 0 then "alpha" else "beta", payload, i * 17)
		end
		local rawBuf = rec:toBuffer()
		local decoded = Tape.decode(rec:toString())
		assert(#decoded.events == 2 and #decoded.records == 40)
		assert(decoded.records[2].event == "beta" and buffer.len(decoded.records[40].payload) == 0)
		assert(buffer.tostring(decoded.records[2].payload) == "\0\1\127\128\2552")
		assert(buffer.tostring(Tape.encode(decoded)) == buffer.tostring(rawBuf), "re-encode must be byte-identical")

		-- Unannotated TapeInput literal round-trips cleanly and invalid inputs fail closed.
		local litBuf = Tape.encode({
			seed = 5,
			tickRate = 60,
			events = { "move" },
			records = {
				{ tick = 1, playerIndex = 1, event = "move", payload = "ab" },
			},
		})
		local litDecoded = Tape.decode(litBuf)
		assert(
			litDecoded.seed == 5 and #litDecoded.records == 1 and buffer.tostring(litDecoded.records[1].payload) == "ab"
		)
		expectThrows(function()
			Tape.encode({
				events = "bad" :: any,
				records = { { tick = 1, playerIndex = 1, event = "move" } },
			})
		end, "bad events")
		expectThrows(function()
			Tape.encode({
				records = {
					[1] = { tick = 1, playerIndex = 1, event = "move" },
					[3] = { tick = 2, playerIndex = 1, event = "move" },
				},
			})
		end, "bad records")
		expectThrows(function()
			Tape.encode({
				records = { { tick = 1, playerIndex = 1, event = "move", eventId = 9 } },
			})
		end, "bad id")

		-- Recorder capacity enforcement leaves state consistent on rejection.
		local capped = Tape.Recorder.new({ maxRecords = 1, maxBytes = 64 })
		capped:append(1, 1, "ok", "1234", 5)
		expectThrows(function()
			capped:append(2, 1, "ok", "1234", 6)
		end, "maxRecords")
		assert(capped:recordCount() == 1)

		-- Malformed buffer fuzz matrix via tryDecode.
		local function corruptByte(pos: number, val: number): buffer
			local copy = buffer.create(buffer.len(rawBuf))
			buffer.copy(copy, 0, rawBuf, 0, buffer.len(rawBuf))
			buffer.writeu8(copy, pos, val)
			return copy
		end

		local badCases: { { name: string, input: any, opts: TrussReplay.DecodeOptions? } } = {
			{ name = "non-buffer", input = 123 },
			{ name = "truncated-header", input = buffer.create(23) },
			{ name = "bad-magic", input = corruptByte(0, string.byte("X")) },
			{ name = "bad-version", input = corruptByte(4, 2) },
			{ name = "nonzero-flags", input = corruptByte(6, 1) },
			{ name = "nonzero-reserved", input = corruptByte(20, 1) },
			{
				name = "huge-record-count",
				input = (function()
					local b = buffer.create(24)
					buffer.writestring(b, 0, "TRSP")
					buffer.writeu16(b, 4, 1)
					buffer.writeu32(b, 16, 0xFFFFFFFF)
					return b
				end)(),
			},
			{
				name = "duplicate-event-name",
				input = (function()
					local b = buffer.create(24 + 6 + 6)
					buffer.writestring(b, 0, "TRSP")
					buffer.writeu16(b, 4, 1)
					buffer.writeu16(b, 14, 2)
					buffer.writeu16(b, 24, 2)
					buffer.writestring(b, 26, "ab")
					buffer.writeu16(b, 28, 2)
					buffer.writestring(b, 30, "ab")
					return b
				end)(),
			},
			{
				name = "bad-event-id",
				input = (function()
					local b = buffer.create(24 + 3 + 16)
					buffer.writestring(b, 0, "TRSP")
					buffer.writeu16(b, 4, 1)
					buffer.writeu16(b, 14, 1)
					buffer.writeu32(b, 16, 1)
					buffer.writeu16(b, 24, 1)
					buffer.writestring(b, 26, "e")
					buffer.writeu16(b, 27 + 6, 99)
					return b
				end)(),
			},
			{
				name = "trailing-garbage",
				input = buffer.tostring(rawBuf) .. "\0",
			},
			{
				name = "truncated-payload",
				input = string.sub(buffer.tostring(rawBuf), 1, #buffer.tostring(rawBuf) - 1),
			},
			{
				name = "max-records-cap",
				input = rawBuf,
				opts = { maxRecords = 10 },
			},
			{
				name = "empty-event-name",
				input = (function()
					local b = buffer.create(24 + 2)
					buffer.writestring(b, 0, "TRSP")
					buffer.writeu16(b, 4, 1)
					buffer.writeu16(b, 14, 1)
					return b
				end)(),
			},
			{
				name = "event-id-zero",
				input = (function()
					local b = buffer.create(24 + 3 + 16)
					buffer.writestring(b, 0, "TRSP")
					buffer.writeu16(b, 4, 1)
					buffer.writeu16(b, 14, 1)
					buffer.writeu32(b, 16, 1)
					buffer.writeu16(b, 24, 1)
					buffer.writestring(b, 26, "e")
					return b
				end)(),
			},
			{
				name = "zero-events-nonzero-records",
				input = (function()
					local b = buffer.create(24 + 16)
					buffer.writestring(b, 0, "TRSP")
					buffer.writeu16(b, 4, 1)
					buffer.writeu32(b, 16, 1)
					return b
				end)(),
			},
			{
				name = "oversized-string-cap",
				input = string.rep("x", 100),
				opts = { maxBytes = 64 },
			},
			{
				name = "truncated-second-record-header",
				input = string.sub(
					buffer.tostring(Tape.encode({
						events = { "a" },
						records = {
							{ tick = 1, playerIndex = 1, event = "a", payload = string.rep("z", 20) },
							{ tick = 2, playerIndex = 1, event = "a" },
						},
					})),
					1,
					24 + 3 + 16 + 20 + 4
				),
			},
		}

		for _, case in badCases do
			local ok, msg = Tape.tryDecode(case.input, case.opts)
			assert(not ok and type(msg) == "string", `expected tryDecode rejection for {case.name}`)
		end
	end)

	test("Runner.replay reproduces multi-client session and pinpoints fault-injected tick and field", function()
		local recDriver, recState = makeEconomyDriver(nil, false)
		local recorder = Tape.Recorder.new({ seed = 42, tickRate = 60 })
		local expectedStates: { [number]: unknown } = {}

		local scriptEvents = {
			{ tick = 1, player = 1, event = "move", arg = 5 },
			{ tick = 1, player = 2, event = "mine", arg = 50 },
			{ tick = 5, player = 3, event = "move", arg = -3 },
			{ tick = 10, player = 1, event = "mine", arg = 20 },
			{ tick = 14, player = 2, event = "trade", arg = 50 },
			{ tick = 20, player = 3, event = "buy_sword", arg = 80 },
			{ tick = 30, player = 2, event = "move", arg = 2 },
		}

		local resetFn = assert(recDriver.reset, "expected reset")
		local stepFn = assert(recDriver.stepTick, "expected stepTick")
		resetFn(42, 60)
		local prevTick = 1
		for idx, item in scriptEvents do
			if item.tick > prevTick then
				for t = prevTick, item.tick - 1 do
					stepFn(t)
				end
				prevTick = item.tick
			end
			local payload = encodeAction(item.event, item.arg)
			recDriver.apply({
				tick = item.tick,
				playerIndex = item.player,
				eventId = 1,
				event = item.event,
				stateHash = 0,
				payload = payload,
			}, idx)
			local hash = Probe.hash(recDriver.getState())
			expectedStates[idx] = {
				tick = recState.tick,
				players = {
					[1] = table.clone(recState.players[1]),
					[2] = table.clone(recState.players[2]),
					[3] = table.clone(recState.players[3]),
				},
				flags = table.clone(recState.flags),
			}
			recorder:append(item.tick, item.player, item.event, payload, hash)
		end
		stepFn(prevTick)
		local expectedFinalHash = Probe.hash(recDriver.getState())
		local tapeBuf = recorder:finish()

		-- Exit Gate 1: Replay from binary buffer matches identical final hash.
		local replayDriver = makeEconomyDriver(nil, false)
		local okResult = Runner.replay(tapeBuf, replayDriver)
		assert(okResult.ok, "clean replay must succeed")
		assert(okResult.replayedRecords == #scriptEvents)
		assert(okResult.finalHash == expectedFinalHash, "final hash must match recorded session")
		assert(okResult.mismatch == nil)

		-- Exit Gate 2: Fault-injection at tick 14 pinpoints exact tick, record, and field diff.
		local buggyDriver = makeEconomyDriver(14, false)
		local baselineDriver = makeEconomyDriver(nil, false)
		local probe = Probe.new()
		local failResult = Runner.replay(tapeBuf, buggyDriver, {
			baselineDriver = baselineDriver,
			probe = probe,
		})
		assert(not failResult.ok and failResult.mismatch ~= nil)
		local mm = failResult.mismatch :: TrussReplay.ReplayMismatch
		assert(mm.tick == 14 and mm.recordIndex == 5 and mm.event == "trade")
		assert(mm.expectedHash ~= mm.actualHash)
		assert(mm.diffs ~= nil and #mm.diffs == 1)
		assert(mm.diffs[1].path == "players.2.gems" and mm.diffs[1].expected == 1 and mm.diffs[1].actual == 2)
		local lastProbeEv = assert(probe:last(), "expected probe event")
		assert(lastProbeEv.tick == 14)

		-- Also works with `expectedStates` lookup and `stopOnMismatch = false`.
		local buggyDriver2 = makeEconomyDriver(14, false)
		local fullFail = Runner.replay(tapeBuf, buggyDriver2, {
			expectedStates = expectedStates,
			stopOnMismatch = false,
		})
		assert(not fullFail.ok and #fullFail.mismatches == 3)
		local fullDiffs = assert(fullFail.mismatches[1].diffs, "expected fullFail diffs")
		assert(fullDiffs[1].path == "players.2.gems")

		-- Explicit nil state from baselineDriver produces a <root> mismatch diff on Probe.snapshot.
		local nilBaseTape = Tape.encode({ records = { { tick = 1, playerIndex = 1, event = "noop" } } })
		local nilBaseProbe = Probe.new()
		nilBaseProbe:snapshot({ a = 1 })
		local nilBaseRes = Runner.replay(nilBaseTape, {
			apply = function() end,
			getState = function(): unknown
				return { a = 1 }
			end,
		}, {
			baselineDriver = {
				apply = function() end,
				getState = function(): unknown
					return nil
				end,
			},
			probe = nilBaseProbe,
		})
		assert(not nilBaseRes.ok and nilBaseRes.mismatch ~= nil and nilBaseRes.mismatch.diffs ~= nil)
		assert(nilBaseRes.mismatch.diffs[1].path == "<root>")
		local nilSnap = assert(nilBaseProbe:last(), "expected probe event on nil baseline")
		assert(nilSnap.diffs ~= nil and nilSnap.diffs[1].path == "<root>")
	end)

	test(
		"Runner.shrink minimizes noisy tapes for desyncs, duplicate-spend bugs, non-failing, and maxAttempts",
		function()
			-- Case A: 45-event noisy tape where single event #29 (`mine`, amount = -999) triggers a desync.
			local recA = Tape.Recorder.new({ seed = 1, tickRate = 60 })
			for i = 1, 45 do
				if i == 29 then
					recA:append(i, 1, "mine", encodeAction("mine", -999), 0)
				else
					recA:append(i, (i % 3) + 1, "move", encodeAction("move", 1), 0)
				end
			end
			local tapeA = recA:finish()

			local desyncRes = Runner.shrink(tapeA, function(candidate)
				local d = makeEconomyDriver(nil, false)
				local res = Runner.replay(candidate, d, { verifyHashes = false })
				local st = res.finalState :: { players: { [number]: { coins: number } } }
				return st.players[1].coins < 0
			end)
			assert(desyncRes.reproduced and not desyncRes.hitLimit)
			assert(desyncRes.originalCount == 45 and desyncRes.shrunkCount == 1, `got {desyncRes.shrunkCount}`)
			assert(desyncRes.tape.records[1].tick == 29 and desyncRes.tape.records[1].event == "mine")
			assert(#Tape.decode(desyncRes.encoded).records == 1)

			-- Case B: 44-event noisy tape reproducing a 2-event duplicate-spend bug on player 2.
			local recB = Tape.Recorder.new({ seed = 2, tickRate = 60 })
			for i = 1, 44 do
				if i == 12 or i == 37 then
					recB:append(i, 2, "buy_sword", encodeAction("buy_sword", 100), 0)
				else
					recB:append(i, ((i + 1) % 3) + 1, "move", encodeAction("move", 1), 0)
				end
			end
			local tapeB = recB:finish()

			local dupeRes = Runner.shrink(tapeB, function(candidate)
				local d = makeEconomyDriver(nil, true)
				local res = Runner.replay(candidate, d, { verifyHashes = false })
				local st = res.finalState :: { flags: { doubleSpent: boolean } }
				return st.flags.doubleSpent
			end)
			assert(dupeRes.reproduced and not dupeRes.hitLimit)
			assert(
				dupeRes.originalCount == 44 and dupeRes.shrunkCount == 2,
				`expected 2 events, got {dupeRes.shrunkCount}`
			)
			assert(dupeRes.tape.records[1].tick == 12 and dupeRes.tape.records[2].tick == 37)

			-- Case C: Non-failing predicate returns reproduced = false without shrinking.
			local noFail = Runner.shrink(tapeA, function()
				return false
			end)
			assert(not noFail.reproduced and not noFail.hitLimit and noFail.attempts == 1 and noFail.shrunkCount == 45)

			-- Case D: maxAttempts cap stops cleanly and sets hitLimit = true.
			local capped = Runner.shrink(tapeA, function(candidate)
				return #candidate.records >= 1
			end, { maxAttempts = 3 })
			assert(capped.reproduced and capped.hitLimit and capped.attempts == 3)

			-- Case E: Bug reproducing on empty tape shrinks to 0.
			local emptyFail = Runner.shrink(tapeA, function()
				return true
			end)
			assert(emptyFail.reproduced and emptyFail.shrunkCount == 0)
		end
	)
end
