--!strict

local Truss = require("../packages/core/src")
local Test = require("../packages/test/src")
local Net = Truss.Net
local S = Truss.Schema
local App = Truss.App

local BuySchema = S.struct({ id = S.key(), qty = S.int(1, 10) })

local function expectThrows(fn: () -> (), pattern: string?)
	local ok, err = pcall(fn)
	assert(not ok, "expected throw")
	if pattern ~= nil then
		assert(string.find(tostring(err), pattern, 1, true) ~= nil, `expected '{pattern}', got: {err}`)
	end
end

return function(test: (string, () -> ()) -> ())
	test("Net.define enforces schema, rate, UNLIMITED, maxBytes <= 900, and duplicates", function()
		expectThrows(function()
			Net.define({ a = Net.c2s({ rate = Net.UNLIMITED } :: any) })
		end, "schema")
		expectThrows(function()
			Net.define({ a = Net.c2s({ schema = S.bool() } :: any) })
		end, "rate")
		expectThrows(function()
			Net.define({ a = Net.rpc({ schema = S.bool(), response = S.bool() } :: any) })
		end, "rate")
		expectThrows(function()
			Net.define({ a = Net.rpc({ schema = S.bool(), rate = Net.UNLIMITED } :: any) })
		end, "resp")
		expectThrows(function()
			Net.define({ a = Net.c2sUnreliable({ schema = S.bool(), rate = Net.UNLIMITED, maxBytes = 901 }) })
		end, "900")
		expectThrows(function()
			Net.define({ a = Net.s2cUnreliable({ schema = S.bool(), maxBytes = 901 }) })
		end, "900")
		expectThrows(function()
			Net.define({
				a = Net.s2c({ schema = S.bool(), name = "dup" }),
				b = Net.s2c({ schema = S.bool(), name = "dup" }),
			})
		end, "duplicate")
		-- Valid boundary 900 and UNLIMITED
		local c = Net.define({
			u = Net.c2sUnreliable({ schema = S.bool(), rate = Net.UNLIMITED, maxBytes = 900 }),
		})
		assert(c.endpoints.u ~= nil)
	end)

	test("publish deferred parenting, duplicate handlers, and wrong-side runtime guards", function()
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local p = players:add("P1", 1)
		local contract = Net.define({
			buy = Net.c2s({ schema = BuySchema, rate = Net.UNLIMITED }),
			toast = Net.s2c({ schema = S.string() }),
			ping = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
		})
		local server = contract.mountServer({ transport = tr, players = players })
		assert(server.folder.Parent == nil, "folder must stay unparented before publish()")
		expectThrows(function()
			contract.mountClient({ transport = tr:clientFor(p) })
		end, "not published")

		local app = App.new({ players = players })
		local parentedInInit = false
		app:add("shop", {
			init = function()
				parentedInInit = server.folder.Parent ~= nil
			end,
		})
		local fakeRep = { Name = "ReplicatedStorage" }
		app:onReady(function()
			server:publish(fakeRep)
		end)
		app:start()
		assert(not parentedInInit)
		assert(server.folder.Parent == fakeRep)

		local client = contract.mountClient({ transport = tr:clientFor(p) })
		-- Duplicate handler throws
		server:on(contract.endpoints.buy, function() end)
		expectThrows(function()
			server:on(contract.endpoints.buy, function() end)
		end, "duplicate handler")
		-- Wrong-side method calls throw at runtime
		expectThrows(function()
			(server :: any):call(contract.endpoints.ping, 1)
		end, "server handle")
		expectThrows(function()
			(client :: any):handle(contract.endpoints.ping, function()
				return 1
			end)
		end, "client handle")
		expectThrows(function()
			(server :: any):fire(contract.endpoints.buy, p, { id = "a", qty = 1 })
		end)
		expectThrows(function()
			(client :: any):on(contract.endpoints.buy, function() end)
		end)
	end)

	test("rpc uses one shared pair of remotes and handles sync, async, throw, invalid resp, and timeout", function()
		local clock = Test.FakeClock.new(0)
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local p = players:add("P1", 1)
		local errs: { string } = {}
		local contract = Net.define({
			r1 = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
			r2 = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
			r3 = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
		})
		local server = contract.mountServer({
			transport = tr,
			clock = clock.now,
			after = clock.after,
			onError = function(m: string)
				table.insert(errs, m)
			end,
		})
		server:publish()
		local names = tr:remoteNames()
		assert(table.concat(names, ",") == "__truss_rpc_req,__truss_rpc_res", table.concat(names, ","))

		local client = contract.mountClient({ transport = tr:clientFor(p), after = clock.after })
		server:handle(contract.endpoints.r1, function(_, n: number)
			return n * 2
		end)
		server:handle(contract.endpoints.r2, function()
			error("secret_db_error")
		end)
		server:handle(contract.endpoints.r3, function()
			return ("not_an_int" :: unknown) :: number
		end)

		local okRes = client:call(contract.endpoints.r1, 21)
		assert(okRes.ok and okRes.data == 42)
		local errRes = client:call(contract.endpoints.r2, 1)
		assert(not errRes.ok and errRes.code == "INTERNAL")
		local badRes = client:call(contract.endpoints.r3, 1)
		assert(not badRes.ok and badRes.code == "INTERNAL")
		assert(#errs == 2)

		-- Timeout (default 5s)
		tr.dropRpc = true
		local timed: any = nil
		local co = coroutine.create(function()
			timed = client:call(contract.endpoints.r1, 5)
		end)
		coroutine.resume(co)
		clock:advance(4.9)
		assert(timed == nil)
		clock:advance(0.1)
		assert(timed ~= nil and not timed.ok and timed.code == "TIMEOUT")
	end)

	test("rpc maxPending, duplicate reqId, global silent drop, and endpoint RATE_LIMITED reply", function()
		local clock = Test.FakeClock.new(0)
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local p = players:add("P1", 1)
		local rejects: { Truss.RejectEntry } = {}
		local contract = Net.define({
			slow = Net.rpc({ schema = S.int(), response = S.int(), rate = { burst = 5, perSec = 0 } }),
		})
		local server = contract.mountServer({
			transport = tr,
			clock = clock.now,
			after = clock.after,
			maxPending = 2,
			globalRate = { burst = 6, perSec = 0 },
			onReject = function(batch: { Truss.RejectEntry })
				for _, e in batch do
					table.insert(rejects, e)
				end
			end,
		})
		local resumes: { () -> () } = {}
		server:handle(contract.endpoints.slow, function(_, n: number)
			local co = coroutine.running()
			table.insert(resumes, function()
				coroutine.resume(co)
			end)
			coroutine.yield()
			return n
		end)
		server:publish()
		local client = contract.mountClient({ transport = tr:clientFor(p), after = clock.after })

		-- 2 open pending RPCs (consumes global 1,2 and endpoint 1,2)
		local r1: any, r2: any = nil, nil
		coroutine.resume(coroutine.create(function()
			r1 = client:call(contract.endpoints.slow, 1, 10)
		end))
		coroutine.resume(coroutine.create(function()
			r2 = client:call(contract.endpoints.slow, 2, 10)
		end))
		-- 3rd hits maxPending -> BUSY reply (global 3, endpoint 3)
		local r3 = client:call(contract.endpoints.slow, 3, 10)
		assert(not r3.ok and r3.code == "BUSY")

		-- Duplicate reqId (1) -> silent drop (no reply, global 4, endpoint 4)
		tr:sendRaw(p, "__truss_rpc_req", "slow", 1, 99)
		assert(r1 == nil)

		-- 5th consumes last endpoint token (hits maxPending -> BUSY, global 5, endpoint 5)
		local r5 = client:call(contract.endpoints.slow, 5, 10)
		assert(not r5.ok and r5.code == "BUSY")

		-- 6th hits endpoint bucket empty -> RATE_LIMITED reply (global 6)
		local r6 = client:call(contract.endpoints.slow, 6, 10)
		assert(not r6.ok and r6.code == "RATE_LIMITED")

		-- 7th hits global bucket empty -> SILENT drop (times out, no reply!)
		local r7: any = nil
		coroutine.resume(coroutine.create(function()
			r7 = client:call(contract.endpoints.slow, 7, 2)
		end))
		assert(r7 == nil, "global rate limit must silently drop without reply")
		clock:advance(2)
		assert(r7 ~= nil and not r7.ok and r7.code == "TIMEOUT")

		-- Verify aggregated rejects (3 BUSY + 2 RATE_LIMITED in batch)
		server:flushRejects()
		local busyCount, rlCount = 0, 0
		for _, e in rejects do
			if e.code == "BUSY" then
				busyCount += e.count
			elseif e.code == "RATE_LIMITED" then
				rlCount += e.count
			end
		end
		assert(busyCount == 3 and rlCount == 2, `busy={busyCount} rl={rlCount}`)
		for _, fn in resumes do
			fn()
		end
		assert(r1.ok and r1.data == 1 and r2.ok and r2.data == 2)
	end)

	test("inFlight double-spend protection under yield and unlock on completion/error", function()
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local p = players:add("P1", 1)
		local contract = Net.define({
			claim = Net.rpc({ schema = S.key(), response = S.bool(), rate = Net.UNLIMITED, inFlight = true }),
			tap = Net.c2s({ schema = S.int(), rate = Net.UNLIMITED, inFlight = true }),
		})
		local server = contract.mountServer({ transport = tr, onError = function() end })
		local resumeRpc: (() -> ())? = nil
		local rpcCalls, shouldThrow = 0, false
		server:handle(contract.endpoints.claim, function()
			rpcCalls += 1
			local co = coroutine.running()
			resumeRpc = function()
				coroutine.resume(co)
			end
			coroutine.yield()
			if shouldThrow then
				error("fail")
			end
			return true
		end)
		local resumeTap: (() -> ())? = nil
		local tapCalls = 0
		server:on(contract.endpoints.tap, function()
			tapCalls += 1
			local co = coroutine.running()
			resumeTap = function()
				coroutine.resume(co)
			end
			coroutine.yield()
		end)
		server:publish()
		local client = contract.mountClient({ transport = tr:clientFor(p) })

		local first: any = nil
		coroutine.resume(coroutine.create(function()
			first = client:call(contract.endpoints.claim, "chest")
		end))
		local second = client:call(contract.endpoints.claim, "chest")
		assert(not second.ok and second.code == "BUSY")
		assert(rpcCalls == 1)
		shouldThrow = true
		(resumeRpc :: () -> ())()
		assert(not first.ok and first.code == "INTERNAL")

		-- Unlocked even after throw
		shouldThrow = false
		local third: any = nil
		coroutine.resume(coroutine.create(function()
			third = client:call(contract.endpoints.claim, "chest")
		end));
		(resumeRpc :: () -> ())()
		assert(third.ok and third.data == true and rpcCalls == 2)

		-- c2s inFlight
		client:fire(contract.endpoints.tap, 1)
		client:fire(contract.endpoints.tap, 2)
		assert(tapCalls == 1);
		(resumeTap :: () -> ())()
		client:fire(contract.endpoints.tap, 3)
		assert(tapCalls == 2)
	end)

	test("ordered unreliable drops stale sequences, dropUnreliable drops, and s2c checkOutgoing", function()
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local p = players:add("P1", 1)
		local contract = Net.define({
			move = Net.c2sUnreliable({ schema = S.int(), rate = Net.UNLIMITED, ordered = true, maxBytes = 64 }),
			snap = Net.s2cUnreliable({ schema = S.int(), ordered = true, maxBytes = 64 }),
		})
		local server = contract.mountServer({ transport = tr, players = players, checkOutgoing = true })
		local srvSeen: { number } = {}
		server:on(contract.endpoints.move, function(_, v: number)
			table.insert(srvSeen, v)
		end)
		server:publish()
		local client = contract.mountClient({ transport = tr:clientFor(p) })
		local cliSeen: { number } = {}
		client:on(contract.endpoints.snap, function(v: number)
			table.insert(cliSeen, v)
		end)

		tr.holdUnreliable = true
		client:fire(contract.endpoints.move, 10)
		client:fire(contract.endpoints.move, 20)
		client:fire(contract.endpoints.move, 30)
		tr:flushUnreliable(true)
		assert(table.concat(srvSeen, ",") == "30", table.concat(srvSeen, ","))

		server:fire(contract.endpoints.snap, p, 1)
		server:fire(contract.endpoints.snap, p, 2)
		server:fire(contract.endpoints.snap, p, 3)
		tr:flushUnreliable(true)
		assert(table.concat(cliSeen, ",") == "3", table.concat(cliSeen, ","))

		tr.holdUnreliable = false
		tr.dropUnreliable = true
		client:fire(contract.endpoints.move, 40)
		assert(#srvSeen == 1)

		tr.dropUnreliable = false
		expectThrows(function()
			server:fire(contract.endpoints.snap, p, 1.5)
		end, "invalid outgoing")
	end)

	test("onReject aggregates into single callback per window and checkOutgoing=false skips", function()
		local clock = Test.FakeClock.new(0)
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local p = players:add("P1", 1)
		local callbacks, totalCount = 0, 0
		local contract = Net.define({
			buy = Net.c2s({ schema = BuySchema, rate = Net.UNLIMITED }),
			note = Net.s2c({ schema = S.int() }),
		})
		local server = contract.mountServer({
			transport = tr,
			clock = clock.now,
			after = clock.after,
			rejectWindow = 1,
			checkOutgoing = false,
			onReject = function(batch: { Truss.RejectEntry })
				callbacks += 1
				for _, e in batch do
					totalCount += e.count
				end
			end,
		})
		server:publish()
		for _ = 1, 25 do
			tr:sendRaw(p, "buy", { id = "x", qty = 999 })
		end
		assert(callbacks == 0)
		clock:advance(1)
		assert(callbacks == 1 and totalCount == 25)
		-- checkOutgoing = false does not throw
		server:fire(contract.endpoints.note, p, ("skip" :: unknown) :: number)
	end)

	test("DMN precedence: select(#) checked before inFlight, and fuzzEndpoint zero handler calls", function()
		local clock = Test.FakeClock.new(0)
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local p = players:add("P1", 1)
		local contract = Net.define({
			buy = Net.c2s({ schema = BuySchema, rate = { burst = 50, perSec = 50 } }),
			move = Net.c2sUnreliable({ schema = S.int(0, 100), rate = { burst = 50, perSec = 50 }, ordered = true }),
			claim = Net.rpc({
				schema = BuySchema,
				response = S.bool(),
				rate = { burst = 50, perSec = 50 },
				inFlight = true,
			}),
		})
		local server =
			contract.mountServer({ transport = tr, clock = clock.now, after = clock.after, players = players })
		local buyCalls, moveCalls, claimCalls = 0, 0, 0
		server:on(contract.endpoints.buy, function()
			buyCalls += 1
		end)
		server:on(contract.endpoints.move, function()
			moveCalls += 1
		end)
		local resumeClaim: (() -> ())? = nil
		server:handle(contract.endpoints.claim, function()
			claimCalls += 1
			local co = coroutine.running()
			resumeClaim = function()
				coroutine.resume(co)
			end
			coroutine.yield()
			return true
		end)
		server:publish()

		Test.fuzzEndpoint(contract.endpoints.buy, {
			transport = tr,
			player = p,
			name = "buy",
			handlerCalls = function()
				return buyCalls
			end,
			clock = clock,
		})
		Test.fuzzEndpoint(contract.endpoints.move, {
			transport = tr,
			player = p,
			name = "move",
			ordered = true,
			handlerCalls = function()
				return moveCalls
			end,
			clock = clock,
		})
		Test.fuzzEndpoint(contract.endpoints.claim, {
			transport = tr,
			player = p,
			name = "claim",
			kind = "rpc",
			handlerCalls = function()
				return claimCalls
			end,
			clock = clock,
		})
		assert(buyCalls == 0 and moveCalls == 0 and claimCalls == 0)

		-- While inFlight, extra arg returns INVALID (row 4) before BUSY (row 5)
		clock:advance(10)
		local client = contract.mountClient({ transport = tr:clientFor(p) })
		coroutine.resume(coroutine.create(function()
			client:call(contract.endpoints.claim, { id = "ok", qty = 1 })
		end))
		local gotCode: string? = nil
		local cliTr = tr:clientFor(p)
		local resRemote = cliTr.remote(cliTr.folder("TrussNet", false), "__truss_rpc_res")
		resRemote.OnClientEvent.Connect(resRemote.OnClientEvent, function(id: unknown, _ok: unknown, body: unknown)
			if id == 777 then
				gotCode = body :: string
			end
		end)
		tr:sendRaw(p, "__truss_rpc_req", "claim", 777, { id = "ok", qty = 1 }, "extra")
		assert(gotCode == "INVALID", `expected INVALID before BUSY, got {gotCode}`)
		-- Evict player while inFlight -> completes cleanly without sending reply
		players:remove(p);
		(resumeClaim :: () -> ())()
	end)

	test("default global rate 200/s, default maxPending 8, fireAll, codec round-trip, and u32 wraparound", function()
		local clock = Test.FakeClock.new(0)
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local p1 = players:add("P1", 1)
		local p2 = players:add("P2", 2)
		local upper = S.codec(S.string({ max = 16 }), function(raw: string)
			return true, string.upper(raw)
		end, function(val: string)
			return string.lower(val)
		end)
		local contract = Net.define({
			ping = Net.c2s({ schema = S.void(), rate = Net.UNLIMITED }),
			echo = Net.c2s({ schema = upper, rate = Net.UNLIMITED }),
			broadcast = Net.s2cUnreliable({ schema = upper, ordered = true, maxBytes = 64 }),
			echoRpc = Net.rpc({ schema = upper, response = upper, rate = Net.UNLIMITED }),
			hold = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
			pos = Net.c2sUnreliable({ schema = S.int(), rate = Net.UNLIMITED, ordered = true }),
		})
		local server =
			contract.mountServer({ transport = tr, players = players, clock = clock.now, after = clock.after })
		local pings = 0
		server:on(contract.endpoints.ping, function()
			pings += 1
		end)
		local lastEcho = ""
		server:on(contract.endpoints.echo, function(_, v: string)
			lastEcho = v
		end)
		server:handle(contract.endpoints.echoRpc, function(_, v: string)
			return v
		end)
		local resumes: { () -> () } = {}
		server:handle(contract.endpoints.hold, function(_, n: number)
			local co = coroutine.running()
			table.insert(resumes, function()
				coroutine.resume(co)
			end)
			coroutine.yield()
			return n
		end)
		local posSeen: { number } = {}
		server:on(contract.endpoints.pos, function(_, n: number)
			table.insert(posSeen, n)
		end)
		server:publish()
		local c1 = contract.mountClient({ transport = tr:clientFor(p1), after = clock.after })
		local c2 = contract.mountClient({ transport = tr:clientFor(p2), after = clock.after })

		-- Default 200 global burst
		for _ = 1, 205 do
			c1:fire(contract.endpoints.ping, nil)
		end
		assert(pings == 200, `expected 200, got {pings}`)
		clock:advance(1)

		-- Default 8 maxPending
		for i = 1, 8 do
			coroutine.resume(coroutine.create(function()
				c1:call(contract.endpoints.hold, i, 10)
			end))
		end
		local ninth = c1:call(contract.endpoints.hold, 9, 10)
		assert(not ninth.ok and ninth.code == "BUSY")
		for _, fn in resumes do
			fn()
		end

		-- Codec round-trip across c2s, s2c fireAll, and rpc
		c1:fire(contract.endpoints.echo, "Hello")
		assert(lastEcho == "HELLO")
		local b1, b2 = "", ""
		c1:on(contract.endpoints.broadcast, function(v: string)
			b1 = v
		end)
		c2:on(contract.endpoints.broadcast, function(v: string)
			b2 = v
		end)
		server:fireAll(contract.endpoints.broadcast, "World")
		assert(b1 == "WORLD" and b2 == "WORLD")
		local rpcRes = c1:call(contract.endpoints.echoRpc, "Truss")
		assert(rpcRes.ok and rpcRes.data == "TRUSS")

		-- u32 sequence wraparound: 0xFFFFFFFF -> 0 accepted, stale 0xFFFFFFFF dropped
		tr:sendRaw(p1, "pos", 4294967295, 1)
		tr:sendRaw(p1, "pos", 0, 2)
		tr:sendRaw(p1, "pos", 4294967295, 3)
		assert(table.concat(posSeen, ",") == "1,2", table.concat(posSeen, ","))
	end)

	test(
		"audit regressions: ClientOptions.timeout, optional omit, ordered fireAll guard, mid-dispatch unsub, encode throw, folder isolation, vec3 fuzz",
		function()
			local clock = Test.FakeClock.new(0)
			local tr = Test.MockTransport.new()
			local players = Test.MockPlayers.new()
			local p = players:add("P1", 1)
			local badCodec = S.codec(S.int(), function(n: number)
				return true, n
			end, function(n: number)
				if n < 0 then
					error("encode_boom")
				end
				return n
			end)
			local c = Net.define({
				slow = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
				opt = Net.c2s({ schema = S.optional(S.int()), rate = Net.UNLIMITED }),
				optRpc = Net.rpc({ schema = S.nullable(S.int()), response = S.int(), rate = Net.UNLIMITED }),
				ord = Net.s2cUnreliable({ schema = S.int(), ordered = true }),
				msg = Net.s2c({ schema = S.int() }),
				enc = Net.rpc({ schema = badCodec, response = S.int(), rate = Net.UNLIMITED }),
				vec = Net.c2s({ schema = S.vec3(), rate = Net.UNLIMITED }),
			})
			-- Ordered fireAll without players throws instead of dropping seq
			local srvNoP = c.mountServer({ name = "NoP", transport = tr })
			expectThrows(function()
				srvNoP:fireAll(c.endpoints.ord, 1)
			end, "players")
			srvNoP:destroy()

			local srv = c.mountServer({ transport = tr, players = players, clock = clock.now, after = clock.after })
			local optCalls, optRpcCalls, vecCalls, encCalls = 0, 0, 0, 0
			srv:on(c.endpoints.opt, function(_, v)
				assert(v == nil)
				optCalls += 1
			end)
			srv:handle(c.endpoints.optRpc, function(_, v)
				assert(v == nil)
				optRpcCalls += 1
				return 7
			end)
			srv:on(c.endpoints.vec, function()
				vecCalls += 1
			end)
			srv:handle(c.endpoints.enc, function(_, n: number)
				encCalls += 1
				return n
			end)
			srv:publish()

			-- ClientOptions.timeout overrides default 5s when endpoint omits timeout
			local cli = c.mountClient({ transport = tr:clientFor(p), after = clock.after, timeout = 15 })
			tr.dropRpc = true
			local res15: any = nil
			coroutine.resume(coroutine.create(function()
				res15 = cli:call(c.endpoints.slow, 1)
			end))
			clock:advance(10)
			assert(res15 == nil, "ClientOptions.timeout must not expire at 5s")
			clock:advance(5)
			assert(res15 ~= nil and not res15.ok and res15.code == "TIMEOUT")
			tr.dropRpc = false

			-- Omitted optional/nullable payload accepted
			tr:sendRaw(p, "opt")
			assert(optCalls == 1)
			local got7 = false
			local cliTr = tr:clientFor(p)
			local rr = cliTr.remote(cliTr.folder("TrussNet", false), "__truss_rpc_res")
			rr.OnClientEvent.Connect(rr.OnClientEvent, function(id: unknown, ok: unknown, body: unknown)
				if id == 55 and ok == true and body == 7 then
					got7 = true
				end
			end)
			tr:sendRaw(p, "__truss_rpc_req", "optRpc", 55)
			assert(optRpcCalls == 1 and got7)

			-- Encode throw in client:call does not leak timer or send
			expectThrows(function()
				cli:call(c.endpoints.enc, -1)
			end, "encode_boom")
			assert(encCalls == 0)

			-- Mid-dispatch unsubscribe skips sibling listener
			local secondCalled = false
			local unsub2: (() -> ())? = nil
			cli:on(c.endpoints.msg, function()
				assert(unsub2)()
			end)
			unsub2 = cli:on(c.endpoints.msg, function()
				secondCalled = true
			end)
			srv:fire(c.endpoints.msg, p, 9)
			assert(not secondCalled)

			-- Folder isolation on shared MockTransport
			local c2 = Net.define({ msg = Net.c2s({ schema = S.int(), rate = Net.UNLIMITED }) })
			local sA = c2.mountServer({ name = "Shop", transport = tr })
			local sB = c2.mountServer({ name = "Combat", transport = tr })
			local aHits, bHits = 0, 0
			sA:on(c2.endpoints.msg, function()
				aHits += 1
			end)
			sB:on(c2.endpoints.msg, function()
				bHits += 1
			end)
			sA:publish()
			sB:publish()
			local cliA = c2.mountClient({ name = "Shop", transport = tr:clientFor(p) })
			cliA:fire(c2.endpoints.msg, 1)
			assert(aHits == 1 and bHits == 0)

			-- Fuzz vec3 endpoint (including nil, number, bool, buffer, function) without crashing
			Test.fuzzEndpoint(c.endpoints.vec, {
				transport = tr,
				player = p,
				name = "vec",
				handlerCalls = function()
					return vecCalls
				end,
				clock = clock,
			})
			assert(vecCalls == 0)

			-- Evict invalidates player alive token so a yielding evicted RPC does not reply or clobber a new RPC
			local tempP = players:add("Temp", 99)
			local cEv = Net.define({
				buy = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED, inFlight = true }),
			})
			local srvEv = cEv.mountServer({
				name = "Evict",
				transport = tr,
				players = players,
				clock = clock.now,
				after = clock.after,
			})
			local resumes: { () -> () } = {}
			srvEv:handle(cEv.endpoints.buy, function(_, v: number)
				local co = coroutine.running()
				table.insert(resumes, function()
					coroutine.resume(co)
				end)
				coroutine.yield()
				return v * 10
			end)
			srvEv:publish()
			local evReplies: { { id: unknown, ok: unknown, body: unknown } } = {}
			local evCliTr = tr:clientFor(tempP)
			local evRes = evCliTr.remote(evCliTr.folder("Evict", false), "__truss_rpc_res")
			evRes.OnClientEvent.Connect(evRes.OnClientEvent, function(id: unknown, ok: unknown, body: unknown)
				table.insert(evReplies, { id = id, ok = ok, body = body })
			end)
			tr:sendRaw(tempP, "Evict\0__truss_rpc_req", "buy", 1, 2)
			assert(#resumes == 1)
			srvEv:evict(tempP)
			-- After evict, a second RPC with same reqId and inFlight = true is accepted
			tr:sendRaw(tempP, "Evict\0__truss_rpc_req", "buy", 1, 3)
			assert(#resumes == 2, "evict must clear inFlight and pending state")
			-- Resuming evicted first handler must NOT emit a reply or unlock inFlight for the second
			resumes[1]()
			assert(#evReplies == 0, "evicted RPC must not send reply")
			-- Second RPC is still inFlight, so a third call gets BUSY
			tr:sendRaw(tempP, "Evict\0__truss_rpc_req", "buy", 2, 4)
			assert(#evReplies == 1 and evReplies[1].id == 2 and evReplies[1].body == "BUSY")
			-- Resuming second RPC delivers its reply
			resumes[2]()
			assert(#evReplies == 2 and evReplies[2].id == 1 and evReplies[2].ok == true and evReplies[2].body == 30)
			players:remove(tempP)
			srvEv:destroy()
		end
	)

	test("fuzzEndpoint hits custom folder, dropRpc ignores non-RPC suffix, and destroy checks identity", function()
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local clock = Test.FakeClock.new(0)
		local p = players:add("P1", 1)
		local c = Net.define({
			buy = Net.c2s({ schema = S.int(1, 5), rate = { burst = 10, perSec = 10 } }),
			foo__truss_rpc_req = Net.c2s({ schema = S.int(), rate = Net.UNLIMITED }),
			ping = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
		})
		local rejected = 0
		local srv = c.mountServer({
			name = "Shop",
			transport = tr,
			clock = clock.now,
			after = clock.after,
			onReject = function(batch)
				for _, e in batch do
					rejected += e.count
				end
			end,
		})
		local buyCalls, suffixCalls, pingCalls = 0, 0, 0
		srv:on(c.endpoints.buy, function()
			buyCalls += 1
		end)
		srv:on(c.endpoints.foo__truss_rpc_req, function()
			suffixCalls += 1
		end)
		srv:handle(c.endpoints.ping, function(_, n: number)
			pingCalls += 1
			return n
		end)
		srv:publish()

		Test.fuzzEndpoint(c.endpoints.buy, {
			transport = tr,
			player = p,
			name = "buy",
			folder = "Shop",
			handlerCalls = function()
				return buyCalls
			end,
			clock = clock,
		})
		srv:flushRejects()
		assert(buyCalls == 0 and rejected > 0, `fuzzEndpoint must hit named folder; rejected={rejected}`)

		local rejectedBefore = rejected
		Test.fuzzEndpoint(c.endpoints.ping, {
			transport = tr,
			player = p,
			name = "ping",
			folder = "Shop",
			kind = "rpc",
			handlerCalls = function()
				return pingCalls
			end,
			clock = clock,
		})
		srv:flushRejects()
		assert(pingCalls == 0 and rejected > rejectedBefore, "fuzzEndpoint rpc must hit named folder")

		-- dropRpc does not drop a regular endpoint ending in __truss_rpc_req (refill global bucket after fuzz burst)
		clock:advance(10)
		local cli = c.mountClient({ name = "Shop", transport = tr:clientFor(p), after = clock.after })
		tr.dropRpc = true
		cli:fire(c.endpoints.foo__truss_rpc_req, 42)
		assert(suffixCalls == 1, "dropRpc must not drop non-RPC endpoint sharing suffix")
		tr.dropRpc = false

		-- Destroying an older replaced folder does not remove the newer folder of the same name
		local f1 = tr.folder("Dup", true)
		f1.Parent = true
		local f2 = tr.folder("Dup", true)
		f2.Parent = true
		f1:Destroy()
		assert(tr.folder("Dup", false) == f2, "destroying replaced folder must not delete newer folder")

		cli:destroy()
		srv:destroy()
	end)

	test("client:call handles destroy inside encode and FireServer throw without leaking pending", function()
		local players = Test.MockPlayers.new()
		local clock = Test.FakeClock.new(0)
		local tr = Test.MockTransport.new()
		local p = players:add("P1", 1)
		local cliRef: any = nil
		local destroyCodec = S.codec(S.int(), function(n: number)
			return true, n
		end, function(n: number)
			if n == 99 and cliRef ~= nil then
				cliRef:destroy()
			end
			return n
		end)
		local c = Net.define({
			go = Net.rpc({ schema = destroyCodec, response = S.int(), rate = Net.UNLIMITED }),
		})
		local srv = c.mountServer({ transport = tr, clock = clock.now, after = clock.after })
		local calls = 0
		srv:handle(c.endpoints.go, function(_, n: number)
			calls += 1
			return n
		end)
		srv:publish()
		local cli = c.mountClient({ transport = tr:clientFor(p), after = clock.after })
		cliRef = cli
		local res = cli:call(c.endpoints.go, 99)
		assert(not res.ok and res.code == "TIMEOUT" and calls == 0)
		local encRan = false
		local cDead = Net.define({
			go = Net.rpc({
				schema = S.codec(S.int(), function(n: number)
					return true, n
				end, function(n: number)
					encRan = true
					return n
				end),
				response = S.int(),
				rate = Net.UNLIMITED,
			}),
		})
		local sDead = cDead.mountServer({ name = "Dead", transport = tr, after = clock.after })
		sDead:publish()
		local cliDead = cDead.mountClient({ name = "Dead", transport = tr:clientFor(p), after = clock.after })
		cliDead:destroy()
		local deadRes = cliDead:call(cDead.endpoints.go, 1)
		assert(not deadRes.ok and deadRes.code == "TIMEOUT" and not encRan)
		sDead:destroy()

		-- FireServer throw cleans pending and propagates error; subsequent destroy is clean
		local base = tr:clientFor(p)
		local failNext = true
		local wrappingTr = {
			folder = base.folder,
			remote = function(f: any, n: string, u: boolean?)
				local r = base.remote(f, n, u)
				if n == "__truss_rpc_req" then
					local orig = r.FireServer
					local wrapped: any = {
						Name = r.Name,
						Parent = r.Parent,
						OnServerEvent = r.OnServerEvent,
						OnClientEvent = r.OnClientEvent,
						FireClient = r.FireClient,
						FireAllClients = r.FireAllClients,
						FireServer = function(_: any, ...: unknown)
							if failNext then
								failNext = false
								error("fire_boom")
							end
							orig(r, ...)
						end,
					}
					return wrapped
				end
				return r
			end,
		}
		local cli2 = c.mountClient({ transport = wrappingTr :: any, after = clock.after })
		expectThrows(function()
			cli2:call(c.endpoints.go, 1)
		end, "fire_boom")
		local okRes = cli2:call(c.endpoints.go, 2)
		assert(okRes.ok and okRes.data == 2)
		cli2:destroy()
		srv:destroy()
	end)

	test("client:on double-unsubscribe does not remove a second registration of the same function", function()
		local players = Test.MockPlayers.new()
		local tr = Test.MockTransport.new()
		local p = players:add("P1", 1)
		local c = Net.define({
			ping = Net.s2c({ schema = S.int() }),
		})
		local srv = c.mountServer({ transport = tr })
		srv:publish()
		local cli = c.mountClient({ transport = tr:clientFor(p) })
		local hits = 0
		local function sharedListener(_n: number)
			hits += 1
		end
		local unsub1 = cli:on(c.endpoints.ping, sharedListener)
		local unsub2 = cli:on(c.endpoints.ping, sharedListener)
		unsub1()
		unsub1()
		srv:fire(c.endpoints.ping, p, 1)
		assert(hits == 1, `expected second listener registration to stay active, got {hits}`)
		unsub2()
		srv:fire(c.endpoints.ping, p, 2)
		assert(hits == 1)
		cli:destroy()
		srv:destroy()
	end)

	test("Net rejects reused endpoint handles, NaN maxPending, and clears state on destroy", function()
		local sharedEp = Net.c2s({ schema = S.int(), rate = Net.UNLIMITED })
		expectThrows(function()
			Net.define({ a = sharedEp, b = sharedEp })
		end, "reused")

		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local clock = Test.FakeClock.new(0)
		local p = players:add("P1", 1)
		local c = Net.define({
			slow = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
			note = Net.s2c({ schema = S.int() }),
		})
		expectThrows(function()
			c.mountServer({ transport = tr, maxPending = 0 / 0 })
		end, "finite")

		local errors: { string } = {}
		local srv = c.mountServer({
			name = "Tear",
			transport = tr,
			clock = clock.now,
			after = clock.after,
			onError = function(msg)
				table.insert(errors, msg)
			end,
		})
		local resumeFn: (() -> ())? = nil
		srv:handle(c.endpoints.slow, function()
			local co = coroutine.running()
			resumeFn = function()
				coroutine.resume(co)
			end
			coroutine.yield()
			error("late_boom")
		end)
		srv:publish()
		local cli = c.mountClient({ name = "Tear", transport = tr:clientFor(p), after = clock.after })
		coroutine.resume(coroutine.create(function()
			cli:call(c.endpoints.slow, 1)
		end))
		assert(resumeFn ~= nil)
		srv:destroy()
		local resume = assert(resumeFn)
		resume()
		assert(#errors == 0, `expected no onError after server:destroy, got {#errors}`)

		cli:destroy()
		local lateHits = 0
		local unsub = cli:on(c.endpoints.note, function()
			lateHits += 1
		end)
		unsub()
		assert(lateHits == 0)
	end)
end
