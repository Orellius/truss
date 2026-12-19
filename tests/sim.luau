--!strict

local roblox = require("@lune/roblox")
local TrussSim = require("../packages/sim/src")

local State = TrussSim.State
local Effects = TrussSim.Effects
local Sim = TrussSim.Sim

local function expectThrows(fn: () -> (), pattern: string?)
	local ok, err = pcall(fn)
	assert(not ok, "expected function to throw")
	if pattern ~= nil then
		assert(string.find(tostring(err), pattern, 1, true) ~= nil, `expected error containing '{pattern}', got: {err}`)
	end
end

-- Strict mock attribute store enforcing verified Studio 0.751 Server Authority limits.
local function makeStrictStore()
	local data: { [string]: unknown } = {}
	local writes: { { name: string, value: unknown } } = {}
	local count = 0

	local function valueBytes(value: unknown): number
		local kind = typeof(value)
		if kind == "boolean" then
			return 1
		elseif kind == "number" then
			return 8
		elseif kind == "Vector3" then
			return 12
		elseif kind == "CFrame" then
			return 50
		elseif kind == "string" then
			return 4 + #(value :: string)
		end
		error(`unsupported attribute type '{kind}'`)
	end

	local function totalBytes(candidateName: string, candidateValue: unknown): number
		local sum = 0
		for name, val in data do
			if name ~= candidateName then
				sum += #name + 6 + valueBytes(val)
			end
		end
		if candidateValue ~= nil then
			sum += #candidateName + 6 + valueBytes(candidateValue)
		end
		return sum
	end

	local store: any = {}
	function store:GetAttribute(name: string): unknown
		return data[name]
	end
	function store:SetAttribute(name: string, value: unknown)
		assert(#name <= 50, "Attribute name exceeds 50 character limit")
		if value == nil then
			if data[name] ~= nil then
				data[name] = nil
				count -= 1
			end
			table.insert(writes, { name = name, value = nil })
			return
		end
		assert(typeof(value) ~= "buffer", "buffer is not a supported attribute type")
		if type(value) == "string" then
			assert(#value <= 50, "Attribute string exceeds 50 byte limit")
		end
		if data[name] == nil and count + 1 > 64 then
			error("Attribute count exceeds 64 attributes")
		end
		assert(totalBytes(name, value) <= 1024, "Attribute total payload exceeds 1024 bytes")
		if data[name] == nil then
			count += 1
		end
		data[name] = value
		table.insert(writes, { name = name, value = value })
	end
	function store:GetAttributes(): { [string]: unknown }
		return table.clone(data)
	end
	function store.resetWrites()
		table.clear(writes)
	end
	function store.writeCount(): number
		return #writes
	end
	function store.snapshot(): { [string]: unknown }
		return table.clone(data)
	end
	function store.restore(snap: { [string]: unknown })
		table.clear(data)
		count = 0
		for k, v in snap do
			data[k] = v
			count += 1
		end
	end
	return store
end

local function makeMockSignal()
	local listeners: { { fn: (...any) -> (), active: boolean } } = {}
	local sig: any = {}
	function sig:Connect(fn: (...any) -> ())
		local entry = { fn = fn, active = true }
		table.insert(listeners, entry)
		local conn: any = {
			disconnectCalls = 0,
		}
		function conn:Disconnect()
			conn.disconnectCalls += 1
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
		local n = 0
		for _, entry in listeners do
			if entry.active then
				n += 1
			end
		end
		return n
	end
	return sig
end

local function makeMockRunService(isClient: boolean, withPreRender: boolean?)
	local resimulating = false
	local bindings: { { fn: (number) -> (), frequency: any, priority: number, active: boolean, order: number } } = {}
	local nextOrder = 0
	local rollback = makeMockSignal()
	local postSim = makeMockSignal()
	local preRender = if withPreRender ~= false then makeMockSignal() else nil
	local predicted: { { context: any, mode: any } } = {}

	local rs: any = {
		Rollback = rollback,
		PostSimulation = postSim,
		PreRender = preRender,
		predicted = predicted,
	}
	function rs:BindToSimulation(fn: (number) -> (), frequency: any, priority: number?)
		nextOrder += 1
		local entry = {
			fn = fn,
			frequency = frequency,
			priority = priority or 0,
			active = true,
			order = nextOrder,
		}
		table.insert(bindings, entry)
		local conn: any = { disconnectCalls = 0 }
		function conn:Disconnect()
			conn.disconnectCalls += 1
			entry.active = false
		end
		return conn
	end
	function rs:IsResimulating(): boolean
		return resimulating
	end
	function rs:IsClient(): boolean
		return isClient
	end
	function rs:SetPredictionMode(context: any, mode: any)
		table.insert(predicted, { context = context, mode = mode })
	end
	function rs.step(dt: number, isResim: boolean?)
		resimulating = isResim == true
		local sorted = table.clone(bindings)
		table.sort(sorted, function(a, b)
			if a.priority ~= b.priority then
				return a.priority < b.priority
			end
			return a.order < b.order
		end)
		for _, entry in sorted do
			if entry.active then
				entry.fn(dt)
			end
		end
		postSim.fire(dt)
		resimulating = false
	end
	function rs.fireRollback(rollbackTime: number)
		-- Matches verified Studio 0.751: IsResimulating() is false inside Rollback.
		resimulating = false
		rollback.fire(rollbackTime)
	end
	function rs.fireRender(dt: number)
		assert(preRender ~= nil, "PreRender disabled")
		preRender.fire(dt)
	end
	function rs.activeBindings(): number
		local n = 0
		for _, entry in bindings do
			if entry.active then
				n += 1
			end
		end
		return n
	end
	return rs
end

local function makeDestroyable(onDestroy: (() -> ())?)
	local obj: any = { destroyed = 0 }
	function obj:Destroy()
		obj.destroyed += 1
		if onDestroy ~= nil then
			onDestroy()
		end
	end
	return obj
end

return function(test: (string, () -> ()) -> ())
	test("init exports VERSION and public modules only", function()
		assert(TrussSim.VERSION == "0.2.0")
		assert(TrussSim.State and TrussSim.Effects and TrussSim.Sim)
		assert(State.MAX_ATTRIBUTES == 64)
		assert(State.MAX_NAME_BYTES == 50)
		assert(State.MAX_STRING_BYTES == 50)
		assert(State.MAX_PAYLOAD_BYTES == 1024)
	end)

	test("State sorts fieldNames deterministically regardless of insertion order", function()
		local zeroV = roblox.Vector3.new(0, 0, 0) :: any
		local idCf = roblox.CFrame.new(0, 0, 0) :: any
		local s1 = State.define({
			alive = State.bool(true),
			bigU = State.uint(32, 0xFFFFFFFF),
			bigI = State.int(32, -2147483648),
			delta = State.int(8, -128),
			flag1 = State.uint(1, 1),
			hp = State.uint(10, 100),
			tinyI = State.int(2, -2),
			vel = State.fixed(16, 100, -12.346),
			pos = State.vec3(zeroV),
			cf = State.cframe(idCf),
		})
		for i = 2, #s1.fieldNames do
			assert(s1.fieldNames[i - 1] < s1.fieldNames[i], "fieldNames must be sorted")
		end
		-- alive(1)->w0, bigI(32)->w1, bigU(32)->w2, delta(8)+flag1(1)+hp(10)+tinyI(2)=21->w3, vel(16)->w4
		assert(s1.wordCount == 5, `expected 5 words, got {s1.wordCount}`)
		assert(s1.attributeOf("delta") == "s_w3")
		assert(s1.attributeOf("flag1") == "s_w3")
		assert(s1.attributeOf("hp") == "s_w3")
		assert(s1.attributeOf("tinyI") == "s_w3")
		assert(s1.attributeOf("vel") == "s_w4")
	end)

	test("State exact bit-packing, batch writes, and rollback snapshot round-trip", function()
		local zeroV = roblox.Vector3.new(1, 2, 3) :: any
		local idCf = roblox.CFrame.new(4, 5, 6) :: any
		local schema = State.define({
			a_alive = State.bool(true),
			b_flag = State.uint(1, 1),
			c_hp = State.uint(10, 100),
			d_tiny = State.int(2, -2),
			e_delta = State.int(8, -128),
			f_vel = State.fixed(16, 100, -12.346),
			g_bigU = State.uint(32, 0xFFFFFFFF),
			h_bigI = State.int(32, -2147483648),
			i_score = State.number(9007199254740991),
			j_tag = State.string(50, "\0\1\127\128\255"),
			k_pos = State.vec3(zeroV),
			l_cf = State.cframe(idCf),
		})

		-- w0: a_alive(1)+b_flag(1)+c_hp(10)+d_tiny(2)+e_delta(8) = 22 bits
		-- w1: f_vel(16) = 16 bits (22+16 > 32)
		-- w2: g_bigU(32) = 32 bits
		-- w3: h_bigI(32) = 32 bits
		assert(schema.wordCount == 4, `expected 4 words, got {schema.wordCount}`)
		assert(schema.attributeCount == 8)
		assert(schema.attributeOf("a_alive") == "s_w0")
		assert(schema.attributeOf("e_delta") == "s_w0")
		assert(schema.attributeOf("f_vel") == "s_w1")
		assert(schema.attributeOf("g_bigU") == "s_w2")
		assert(schema.attributeOf("h_bigI") == "s_w3")

		local store = makeStrictStore()
		schema.init(store)
		assert(store.writeCount() == 8)
		local snap = schema.read(store)
		assert(snap.a_alive == true)
		assert(snap.b_flag == 1)
		assert(snap.c_hp == 100)
		assert(snap.d_tiny == -2)
		assert(snap.e_delta == -128)
		assert(math.abs(snap.f_vel - -12.35) < 1e-9, `got {snap.f_vel}`)
		assert(snap.g_bigU == 0xFFFFFFFF)
		assert(snap.h_bigI == -2147483648)
		assert(snap.i_score == 9007199254740991)
		assert(snap.j_tag == "\0\1\127\128\255")
		assert(snap.k_pos == zeroV)
		assert(snap.l_cf == idCf)

		-- Updating 4 fields in w0 issues exactly 1 SetAttribute call.
		store.resetWrites()
		schema.write(store, { a_alive = false, c_hp = 1023, d_tiny = 1, e_delta = 127 })
		assert(store.writeCount() == 1, `expected 1 batched write, got {store.writeCount()}`)

		-- Unchanged writes emit 0 SetAttribute calls.
		store.resetWrites()
		schema.write(store, { a_alive = false, c_hp = 1023, j_tag = "\0\1\127\128\255" })
		schema.fields.c_hp.set(store, 1023)
		schema.fields.j_tag.set(store, "\0\1\127\128\255")
		assert(store.writeCount() == 0, `expected 0 writes on unchanged values, got {store.writeCount()}`)

		-- 25 2-byte UTF-8 chars = 50 bytes passes; 26 = 52 bytes fails.
		schema.fields.j_tag.set(store, string.rep("א", 25))
		assert(schema.fields.j_tag.get(store) == string.rep("א", 25))
		expectThrows(function()
			schema.fields.j_tag.set(store, string.rep("א", 26))
		end, "<= 50 bytes")

		-- bind() proxy and rollback restore.
		local saved = store.snapshot()
		local view = schema.bind(store)
		assert(view.target == store)
		view:write({ c_hp = 1, f_vel = 327.67, h_bigI = 2147483647, g_bigU = 0 })
		assert(view.fields.c_hp.get() == 1)
		assert(math.abs(view.fields.f_vel.get() - 327.67) < 1e-9)
		assert(view.fields.h_bigI.get() == 2147483647)
		assert(view.fields.g_bigU.get() == 0)
		view.fields.c_hp.set(2)
		assert(view.fields.c_hp.get() == 2)
		store.restore(saved)
		assert(view:read().c_hp == 1023)
	end)

	test("State.write is atomic on invalid field or value", function()
		local schema = State.define({
			hp = State.uint(10, 100),
			tag = State.string(8, "init"),
		})
		local store = makeStrictStore()
		schema.init(store)
		store.resetWrites()

		expectThrows(function()
			schema.write(store, { tag = "changed", hp = 9999 } :: any)
		end, "out of uint(10) range")
		assert(store.writeCount() == 0, "failed write must not partially mutate direct attrs")
		assert(schema.fields.tag.get(store) == "init")

		expectThrows(function()
			schema.write(store, { hp = 50, unknownField = 1 } :: any)
		end, "unknown field")
		assert(store.writeCount() == 0, "failed write must not partially mutate packed words")
		assert(schema.fields.hp.get(store) == 100)
	end)

	test("State enforces Studio 0.751 attribute count, name, string, payload, and descriptor limits", function()
		-- 64 numbers with 2-byte prefix `p_` gives names `p_a0`..`p_a63` (4-5 bytes, exceeds 1024 bytes).
		-- Test exact 64-bool / 64-word boundaries.
		local ok64: any = {}
		for i = 1, 64 do
			ok64[string.format("n%02d", i)] = State.uint(32, i)
		end
		-- Empty prefix -> `w0`..`w63` (2-3 bytes): 10*(2+14) + 54*(3+14) = 160 + 918 = 1078 > 1024!
		expectThrows(function()
			State.define(ok64, { prefix = "" })
		end, "exceeds 1024-byte cap")

		-- 60 uint32 with empty prefix: 10*16 + 50*17 = 1010 <= 1024.
		local ok60: any = {}
		for i = 1, 60 do
			ok60[string.format("n%02d", i)] = State.uint(32, i)
		end
		local s60 = State.define(ok60, { prefix = "" })
		assert(s60.estimatedBytes == 1010)
		local store60 = makeStrictStore()
		s60.init(store60)

		-- 61 uint32 with empty prefix: 1010 + 17 = 1027 > 1024.
		ok60.n61 = State.uint(32, 61)
		expectThrows(function()
			State.define(ok60, { prefix = "" })
		end, "exceeds 1024-byte cap")

		-- 65 attributes (empty strings: 4+6+3 = 13 bytes each -> 845 <= 1024, hits 64 cap!).
		local tooMany: any = {}
		for i = 1, 65 do
			tooMany[string.format("s%02d", i)] = State.string(0, "")
		end
		expectThrows(function()
			State.define(tooMany, { prefix = "" })
		end, "cap 64")

		-- Attribute name > 50 bytes.
		expectThrows(function()
			State.define({ a = State.bool(false) }, { prefix = string.rep("x", 49) }) -- `x*49` + `w0` = 51
		end, "exceeds 50 bytes")
		local ok50 = State.define({ a = State.bool(false) }, { prefix = string.rep("x", 48) }) -- 50 bytes
		assert(#ok50.attributeOf("a") == 50)

		-- String maxBytes > 50 or default overflow.
		expectThrows(function()
			State.string(51)
		end, "0..50")
		expectThrows(function()
			State.string(4, "hello")
		end, "exceeds 4 bytes")
		expectThrows(function()
			State.string(50, string.rep("א", 26))
		end, "exceeds 50 bytes")

		-- Constructor bounds & NaN.
		expectThrows(function()
			State.uint(0)
		end)
		expectThrows(function()
			State.uint(33)
		end)
		expectThrows(function()
			State.uint(4, 16)
		end)
		expectThrows(function()
			State.int(1)
		end)
		expectThrows(function()
			State.int(4, -9)
		end)
		expectThrows(function()
			State.int(4, 8)
		end)
		expectThrows(function()
			State.fixed(8, 0)
		end)
		expectThrows(function()
			State.fixed(8, 10, 12.8)
		end)
		expectThrows(function()
			State.number(0 / 0)
		end, "non-NaN")
		expectThrows(function()
			State.vec3()
		end, "default required")
		expectThrows(function()
			State.cframe()
		end, "default required")

		-- Forged field descriptor rejected by unforgeable tag.
		expectThrows(function()
			State.define({ bad = { _field = true, kind = "uint", bits = 999, default = 0 } } :: any)
		end, "State field descriptor")

		-- Post-define mutation of source table cannot affect schema.
		local src: any = { hp = State.uint(8, 10) }
		local frozen = State.define(src)
		src.hp = 123
		src.extra = State.bool(true)
		assert(#frozen.fieldNames == 1)
		local st = makeStrictStore()
		assert(frozen.fields.hp.get(st) == 10)

		-- NaN rejected on runtime write/set for number.
		local ns = State.define({ x = State.number(1) })
		expectThrows(function()
			ns.fields.x.set(st, 0 / 0)
		end, "non-NaN")

		-- Works against a real @lune/roblox Instance as well.
		local part = roblox.Instance.new("Part") :: any
		local ps = State.define({ hp = State.uint(10, 50), label = State.string(10, "ok") })
		ps.init(part)
		assert(part:GetAttribute("s_w0") == 50)
		assert(part:GetAttribute("s_a0") == "ok")
		ps.write(part, { hp = 75 })
		assert(ps.read(part).hp == 75)
	end)

	test("Effects deduplicates re-emitted keys, undoes mispredicted effects, and prunes history", function()
		local log: { string } = {}
		local errors: { string } = {}
		local fx = Effects.new({
			historyWindow = 2.0,
			epsilon = 1e-4,
			onError = function(msg)
				table.insert(errors, msg)
			end,
		})

		-- Deferred until flush; FIFO order.
		fx:emit("a", 1.0, function()
			table.insert(log, "play:a")
			return function()
				table.insert(log, "undo:a")
			end
		end)
		fx:emit("b", 1.1, function()
			table.insert(log, "play:b")
		end, function()
			table.insert(log, "undo:b")
		end)
		assert(fx:queuedCount() == 2 and fx:activeCount() == 0)
		assert(#log == 0)

		-- Rollback before flush drops unplayed `b` (`1.1 > 1.0`), keeps `a` (`1.0 <= 1.0`).
		fx:onRollback(1.0)
		assert(fx:queuedCount() == 1)
		fx:flush(1.0)
		assert(#log == 1 and log[1] == "play:a")
		assert(fx:activeCount() == 1 and fx:queuedCount() == 0)

		-- Emit and flush `b` at 1.2 and `c` at 1.3.
		fx:emit("b", 1.2, function()
			table.insert(log, "play:b")
		end, function()
			table.insert(log, "undo:b")
		end)
		fx:emit("c", 1.3, function()
			table.insert(log, "play:c")
			return function()
				table.insert(log, "undo:c")
			end
		end)
		fx:flush(1.3)
		assert(fx:activeCount() == 3)

		-- Rollback to 1.0: `b` and `c` are marked unconfirmed, NOT undone immediately.
		local beforeLen = #log
		fx:onRollback(1.0)
		assert(#log == beforeLen, "rollback must not eagerly undo")

		-- Resimulation re-emits `b` at 1.21 -> confirmed with zero double-fire! `c` is NOT re-emitted.
		fx:emit("b", 1.21, function()
			table.insert(log, "play:b:DUP")
		end)
		-- Duplicate emit on already-confirmed `a` does not play again or extend its timestamp.
		fx:emit("a", 10.0, function()
			table.insert(log, "play:a:DUP")
		end)
		fx:flush(1.3)

		local expected = { "play:a", "play:b", "play:c", "undo:c" }
		assert(#log == #expected, `expected {#expected} events, got {#log}: {table.concat(log, ",")}`)
		for i, v in expected do
			assert(log[i] == v, `event {i}: expected {v}, got {log[i]}`)
		end
		assert(fx:activeCount() == 2)

		-- Prune at t = 3.1: `a` (t=1.0 < 1.1) pruned, `b` (t=1.21 >= 1.1) stays.
		fx:flush(3.1)
		assert(fx:activeCount() == 1)

		-- Throwing play and undo are isolated via pcall.
		fx:emit("boom", 3.2, function()
			error("play-boom")
		end)
		fx:emit("badundo", 3.2, function()
			table.insert(log, "play:badundo")
			return function()
				error("undo-boom")
			end
		end)
		fx:flush(3.2)
		assert(#errors == 1 and string.find(errors[1], "play-boom", 1, true) ~= nil)

		fx:onRollback(3.1)
		fx:flush(3.2)
		assert(#errors == 2 and string.find(errors[2], "undo-boom", 1, true) ~= nil)

		-- destroy() undoes remaining active `b` and ignores later calls.
		fx:destroy()
		assert(log[#log] == "undo:b")
		assert(fx:activeCount() == 0)
		fx:emit("after", 4.0, function()
			error("must not run")
		end)
		fx:flush(4.0)
		fx:destroy()
	end)

	test("Effects.flush cleans up if play calls destroy", function()
		local undone = 0
		local fx = Effects.new()
		fx:emit("selfDestruct", 1.0, function()
			fx:destroy()
			return function()
				undone += 1
			end
		end)
		fx:emit("neverRuns", 1.0, function()
			error("must not run after destroy")
		end)
		fx:flush(1.0)
		assert(undone == 1)
		assert(fx:activeCount() == 0)
	end)

	test("Sim tracks rollback-safe simTime, step ordering, and deferred despawn", function()
		local rs = makeMockRunService(true)
		local errors: { string } = {}
		local sim = Sim.new({
			runService = rs,
			initialTime = 10.0,
			epsilon = 1e-4,
			onError = function(msg)
				table.insert(errors, msg)
			end,
		})

		assert(sim:time() == 10.0)
		expectThrows(function()
			sim:step(function() end, nil, -1000000)
		end, "reserved for sim clock")
		expectThrows(function()
			Sim.new()
		end, "runService option required")
		expectThrows(function()
			Sim.new({ runService = rs, initialTime = 0 / 0 })
		end, "initialTime")

		local seen: { { t: number, resim: boolean } } = {}
		local part = makeDestroyable()
		local cancelledPart = makeDestroyable()

		local stepConn = sim:step(function(_dt, t, resim)
			table.insert(seen, { t = t, resim = resim })
			-- At t == 10.2 during resimulation, request despawn on cancelledPart (should NOT destroy yet).
			if resim and math.abs(t - 10.2) < 1e-3 then
				sim:despawn(cancelledPart)
			end
			if not resim and math.abs(t - 10.3) < 1e-3 then
				sim:despawn(part)
				sim:despawn(part) -- deduplicated
				assert(part.destroyed == 0, "must not destroy inside BindToSimulation")
			end
		end)

		local rbTimes: { number } = {}
		local rbFn = function(rt: number)
			table.insert(rbTimes, rt)
		end
		local unsub1 = sim:onRollback(rbFn)
		local _unsub2 = sim:onRollback(rbFn)
		-- Entry-based unsubscribe: unsub1 twice must NOT detach _unsub2.
		unsub1()
		unsub1()

		sim:onRollback(function()
			error("rb-hook-boom")
		end)

		rs.step(0.1, false) -- simTime 10.1
		rs.step(0.1, false) -- simTime 10.2
		assert(math.abs(seen[1].t - 10.1) < 1e-6 and not seen[1].resim)
		assert(math.abs(seen[2].t - 10.2) < 1e-6)

		-- Rollback to 10.1; replay 10.2 as resimulation.
		rs.fireRollback(10.1)
		assert(math.abs(sim:time() - 10.1) < 1e-6)
		assert(#rbTimes == 1 and rbTimes[1] == 10.1)
		assert(#errors == 1 and string.find(errors[1], "rb-hook-boom", 1, true) ~= nil)

		rs.step(0.1, true) -- simTime 10.2 (resim): stages cancelledPart, PostSimulation skips while resim!
		assert(cancelledPart.destroyed == 0, "must NOT destroy during resimulated PostSimulation")
		assert(sim:pendingDespawns() == 1)

		-- Rollback again to 10.1 cancels cancelledPart before any non-resim PostSimulation.
		rs.fireRollback(10.1)
		assert(sim:pendingDespawns() == 0)

		rs.step(0.1, true) -- 10.2 resim again -> re-stages cancelledPart
		rs.step(0.1, false) -- 10.3 non-resim -> stages part, flushes both once
		assert(cancelledPart.destroyed == 1)
		assert(part.destroyed == 1)
		assert(sim:pendingDespawns() == 0)

		-- Client PreRender flushes emitEffect.
		local played = 0
		sim:emitEffect("fx1", function()
			played += 1
		end)
		assert(played == 0)
		rs.fireRender(0.016)
		assert(played == 1)

		-- Early step disconnect is idempotent.
		stepConn:Disconnect()
		stepConn:Disconnect()
		local countBefore = #seen
		rs.step(0.1, false)
		assert(#seen == countBefore)

		-- predict forwards to mock SetPredictionMode.
		local ctx = roblox.Instance.new("Part") :: any
		sim:predict(ctx, "On" :: any)
		assert(#rs.predicted == 1 and rs.predicted[1].context == ctx)

		-- destroy disconnects all remaining signals and is idempotent.
		sim:destroy()
		assert(rs.activeBindings() == 0)
		assert(rs.Rollback.activeCount() == 0)
		assert(rs.PostSimulation.activeCount() == 0)
		assert(rs.PreRender.activeCount() == 0)
		sim:destroy()
	end)

	test("Sim on server skips PreRender binding and isolates Destroy errors", function()
		local rs = makeMockRunService(false, true)
		local errs: { string } = {}
		local sim = Sim.new({
			runService = rs,
			initialTime = 0,
			onError = function(m)
				table.insert(errs, m)
			end,
		})
		assert(rs.PreRender.activeCount() == 0, "server must not bind PreRender")
		local bad = makeDestroyable(function()
			error("destroy-fail")
		end)
		local good = makeDestroyable()
		sim:despawn(bad)
		sim:despawn(good)
		rs.step(1 / 60, false)
		assert(#errs == 1 and string.find(errs[1], "destroy-fail", 1, true) ~= nil)
		assert(good.destroyed == 1)
		sim:destroy()
	end)

	test("Effects: destroy inside undo still undoes remaining unconfirmed effects", function()
		local undoneA, undoneB = 0, 0
		local fx = Effects.new()
		fx:emit("a", 1.1, function() end, function()
			undoneA += 1
			fx:destroy()
		end)
		fx:emit("b", 1.2, function() end, function()
			undoneB += 1
			fx:destroy()
		end)
		fx:flush(1.2)
		fx:onRollback(1.0)
		fx:flush(1.2)
		assert(undoneA == 1 and undoneB == 1, `expected 1/1 undos, got {undoneA}/{undoneB}`)
		assert(fx:activeCount() == 0)
	end)

	test("Effects: undo error inside play-triggered destroy is reported via onError", function()
		local errs: { string } = {}
		local fx = Effects.new({
			onError = function(msg)
				table.insert(errs, msg)
			end,
		})
		fx:emit("x", 1.0, function()
			fx:destroy()
			return function()
				error("late-undo-boom")
			end
		end)
		fx:flush(1.0)
		assert(#errs == 1 and string.find(errs[1], "late-undo-boom", 1, true) ~= nil)
	end)

	test("Effects: duplicate queued emit preserves earliest timestamp across rollback", function()
		local plays = 0
		local fx = Effects.new()
		fx:emit("hit", 1.0, function()
			plays += 1
		end)
		fx:emit("hit", 1.016, function()
			plays += 10
		end)
		fx:onRollback(1.0)
		assert(fx:queuedCount() == 1, "earlier surviving queued timestamp must not be pushed forward")
		fx:flush(1.016)
		assert(plays == 1)
	end)

	test("Effects: re-entrant onRollback inside play skips newer batch entries and unconfirms current", function()
		local playedA, playedB, playedOld, undoneA = 0, 0, 0, 0
		local fx = Effects.new()
		fx:emit("a", 1.2, function()
			playedA += 1
			fx:onRollback(1.0)
		end, function()
			undoneA += 1
		end)
		fx:emit("b", 1.3, function()
			playedB += 1
		end)
		fx:emit("old", 0.9, function()
			playedOld += 1
		end)
		fx:flush(1.3)
		assert(playedA == 1 and playedB == 0 and playedOld == 1)
		-- Second flush undoes `a` (marked unconfirmed) while keeping `old`.
		fx:flush(1.3)
		assert(undoneA == 1 and fx:activeCount() == 1)
	end)

	test("Effects: rejects non-finite timestamps in emit, onRollback, and flush", function()
		local fx = Effects.new()
		expectThrows(function()
			fx:emit("a", math.huge, function() end)
		end, "finite")
		expectThrows(function()
			fx:emit("a", -math.huge, function() end)
		end, "finite")
		expectThrows(function()
			fx:onRollback(math.huge)
		end, "finite")
		expectThrows(function()
			fx:flush(0 / 0)
		end, "finite")
		expectThrows(function()
			fx:flush(math.huge)
		end, "finite")
		fx:destroy()
	end)

	test("Sim: server emitEffect is a no-op, disconnected steps do not leak, and init cleans up on throw", function()
		local serverRs = makeMockRunService(false, false)
		local serverSim = Sim.new({ runService = serverRs, initialTime = 0 })
		for i = 1, 50 do
			serverSim:emitEffect(`k{i}`, function() end)
		end
		assert(serverSim.effects:queuedCount() == 0, "server emitEffect must not queue")
		serverSim:destroy()

		local clientRs = makeMockRunService(true, true)
		local clientSim = Sim.new({ runService = clientRs, initialTime = 5 })
		local baseItems = #(clientSim.scope :: any)._items
		for _ = 1, 50 do
			local conn = clientSim:step(function() end)
			conn:Disconnect()
			conn:Disconnect()
		end
		assert(#(clientSim.scope :: any)._items == baseItems, "disconnected steps must not grow scope._items")
		assert(clientRs.activeBindings() == 1) -- only internal clock

		-- Non-finite rollbackTime rejected without poisoning _simTime.
		expectThrows(function()
			clientRs.fireRollback(0 / 0)
		end, "finite")
		assert(clientSim:time() == 5)

		-- predict without mode throws a clear error outside Roblox.
		expectThrows(function()
			clientSim:predict(roblox.Instance.new("Part") :: any)
		end, "mode required")

		-- Deferred rollback after destroy does not overwrite _simTime.
		clientSim:destroy()
		clientRs.fireRollback(99)
		assert(clientSim:time() == 5)

		-- Partial failure inside Sim.new cleans up earlier connections.
		local brokenRs = makeMockRunService(true, true)
		function brokenRs.PostSimulation:Connect()
			error("post-sim-boom")
		end
		expectThrows(function()
			Sim.new({ runService = brokenRs, initialTime = 0 })
		end, "post-sim-boom")
		assert(brokenRs.activeBindings() == 0, "clock binding must be disconnected on partial init failure")
		assert(brokenRs.Rollback.activeCount() == 0, "Rollback must be disconnected on partial init failure")
	end)

	test("State: descriptor registry cannot be forged via table.clone and normalizes -0 defaults", function()
		local orig = State.bool(false)
		assert((orig :: any)._tag == nil, "no readable _tag property")
		expectThrows(function()
			State.define({ forged = table.clone(orig :: any) } :: any)
		end, "State field descriptor")
		assert(1 / (State.uint(8, -0).default :: number) > 0)
		assert(1 / (State.int(8, -0).default :: number) > 0)
		assert(1 / (State.fixed(8, 10, -0.04).default :: number) > 0)
	end)
end
