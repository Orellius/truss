--!strict

local roblox = require("@lune/roblox")
local Truss = require("../packages/core/src")
local Test = require("../packages/test/src")

local Scope = Truss.Scope
local Signal = Truss.Signal
local Atom = Truss.Atom
local RateLimit = Truss.RateLimit
local App = Truss.App

local function expectThrows(fn: () -> (), pattern: string?)
	local ok, err = pcall(fn)
	assert(not ok, "expected function to throw")
	if pattern ~= nil then
		assert(string.find(tostring(err), pattern, 1, true) ~= nil, `expected error containing '{pattern}', got: {err}`)
	end
end

return function(test: (string, () -> ()) -> ())
	test("init exports VERSION and public modules only", function()
		assert(Truss.VERSION == "0.1.0")
		assert(Truss.Scope and Truss.Signal and Truss.Atom and Truss.RateLimit)
		assert(Truss.Schema and Truss.Net and Truss.App)
		assert((Truss :: any).Runtime == nil, "internal Runtime must not be exported")
		assert((Truss :: any).Test == nil, "Test lives in packages/test")
		assert(Test.FakeClock and Test.MockPlayers and Test.MockTransport and Test.fuzzEndpoint)
	end)

	test("Scope disposes in LIFO order and is idempotent", function()
		local order: { string } = {}
		local s = Scope.new()
		assert(not s:isDead())
		local child = Scope.new()
		child:add(function()
			table.insert(order, "child")
		end)
		local conn = {
			Disconnect = function()
				table.insert(order, "conn")
			end,
		}
		local part = roblox.Instance.new("Folder")
		local parent = roblox.Instance.new("Folder")
		part.Parent = parent
		local co = coroutine.create(function()
			coroutine.yield()
		end)
		coroutine.resume(co)
		s:add(function()
			table.insert(order, "first")
		end)
		s:add(child)
		s:add(conn)
		s:add(part)
		s:add(co)
		s:add(function()
			assert(s:isDead(), "isDead must be true once clean starts")
			table.insert(order, "last")
		end)
		s:clean()
		assert(s:isDead())
		assert(table.concat(order, ",") == "last,conn,child,first", table.concat(order, ","))
		assert(part.Parent == nil, "Instance should be destroyed")
		assert(coroutine.status(co) == "dead", "thread should be closed")
		s:clean()
		assert(#order == 4, "second clean must be a no-op")
	end)

	test("Scope disposes immediately when adding after clean", function()
		local s = Scope.new()
		s:clean()
		local ran = false
		s:add(function()
			ran = true
		end)
		assert(ran)
	end)

	test("Scope continues LIFO cleanup if one callback throws", function()
		local ran = false
		local s = Scope.new()
		s:add(function()
			ran = true
		end)
		s:add(function()
			error("boom")
		end)
		expectThrows(function()
			s:clean()
		end, "boom")
		assert(ran)
	end)

	test("Signal connect, once, wait, fire, disconnect, and destroy", function()
		local sig = Signal.new()
		local seen: { number } = {}
		local c1 = sig:connect(function(n: number)
			table.insert(seen, n)
		end)
		local onceVal: number? = nil
		sig:once(function(n: number)
			onceVal = n
		end)
		local waited: number? = nil
		local waiter = coroutine.create(function()
			waited = sig:wait()
		end)
		coroutine.resume(waiter)
		sig:fire(10)
		sig:fire(20)
		assert(table.concat(seen, ",") == "10,20")
		assert(onceVal == 10)
		assert(waited == 10)
		c1:Disconnect()
		c1:Disconnect()
		sig:fire(30)
		assert(#seen == 2)
		sig:destroy()
		local deadConn = sig:connect(function() end)
		assert(not deadConn.Connected)
		expectThrows(function()
			sig:wait()
		end, "destroyed")
	end)

	test("Signal fire snapshot ignores disconnect of sibling and new connects", function()
		local sig = Signal.new()
		local calls = 0
		local c2: any
		sig:connect(function()
			calls += 1
			c2:Disconnect()
			sig:connect(function()
				calls += 100
			end)
		end)
		c2 = sig:connect(function()
			calls += 10
		end)
		sig:fire()
		assert(calls == 1, `expected 1, got {calls}`)
	end)

	test("Atom get, set, update, subscribe, no-op on equal, and no derived", function()
		assert((Atom :: any).derived == nil)
		local a = Atom.new(1)
		assert(a:get() == 1)
		local events: { string } = {}
		local unsub = a:subscribe(function(nxt: number, prev: number)
			table.insert(events, `{prev}->{nxt}`)
		end)
		a:set(1)
		assert(#events == 0)
		a:set(2)
		assert(a:get() == 2)
		local v = a:update(function(cur: number)
			return cur + 3
		end)
		assert(v == 5 and a:get() == 5)
		a:update(function(cur: number)
			return cur
		end)
		assert(table.concat(events, ",") == "1->2,2->5")
		unsub()
		a:set(9)
		assert(#events == 2)
	end)

	test("RateLimit token bucket refills, keys by object reference, and evicts", function()
		local clock = Test.FakeClock.new(100)
		local players = Test.MockPlayers.new()
		local p1 = players:add("A", 42)
		local p2 = players:add("A_clone", 42)
		local rl = RateLimit.new(2, 1, clock.now)
		assert(rl:allow(p1))
		assert(rl:allow(p1))
		assert(not rl:allow(p1))
		assert(rl:allow(p2), "must key by Player object reference, not UserId")
		clock:advance(1)
		assert(rl:allow(p1))
		assert(not rl:allow(p1))
		rl:evict(p1)
		assert(rl:allow(p1))
		assert(rl:allow(p1))
		expectThrows(function()
			RateLimit.new(-1, 1)
		end)
	end)

	test("App rejects duplicate service and runs init -> onReady -> start in order", function()
		local log: { string } = {}
		local app = App.new()
		app:add("a", {
			init = function()
				table.insert(log, "init:a")
			end,
			start = function()
				table.insert(log, "start:a")
			end,
		})
		app:add("b", {
			init = function()
				table.insert(log, "init:b")
			end,
			start = function()
				table.insert(log, "start:b")
			end,
		})
		expectThrows(function()
			app:add("a", {})
		end, "cannot add")
		app:onReady(function()
			table.insert(log, "ready")
		end)
		app:start()
		assert(table.concat(log, ",") == "init:a,init:b,ready,start:a,start:b", table.concat(log, ","))
	end)

	test("App aborts start with traceback if init yields or throws", function()
		local app1 = App.new()
		local function yieldingHelper()
			coroutine.yield()
		end
		app1:add("bad", {
			init = function()
				yieldingHelper()
			end,
		})
		expectThrows(function()
			app1:start()
		end, "yieldingHelper")
		assert(app1.scope:isDead())

		local app2 = App.new()
		app2:add("boom", {
			init = function()
				error("init_kaboom")
			end,
		})
		expectThrows(function()
			app2:start()
		end, "init_kaboom")
	end)

	test("App stop runs LIFO async within 25s budget and enforces timeout", function()
		local clock = Test.FakeClock.new(0)
		local order: { string } = {}
		local errors: { string } = {}
		local app = App.new({
			clock = clock.now,
			after = clock.after,
			onError = function(m: string)
				table.insert(errors, m)
			end,
		})
		local function sleep(dt: number)
			local co = coroutine.running()
			clock.after(dt, function()
				coroutine.resume(co)
			end)
			coroutine.yield()
		end
		app:add("first", {
			stop = function()
				table.insert(order, "first:begin")
				sleep(2)
				table.insert(order, "first:end")
			end,
		})
		app:add("second", {
			stop = function()
				table.insert(order, "second:begin")
				sleep(3)
				table.insert(order, "second:end")
			end,
		})
		app:start()
		app.scope:add(function()
			table.insert(order, "scope")
		end)
		local stopCo = coroutine.create(function()
			app:stop()
		end)
		coroutine.resume(stopCo)
		assert(table.concat(order, ",") == "second:begin")
		clock:advance(3)
		assert(table.concat(order, ",") == "second:begin,second:end,first:begin")
		clock:advance(2)
		assert(table.concat(order, ",") == "second:begin,second:end,first:begin,first:end,scope")
		assert(#errors == 0)

		-- Timeout at 25s total budget
		local appT = App.new({
			clock = clock.now,
			after = clock.after,
			onError = function(m: string)
				table.insert(errors, m)
			end,
		})
		local ranOlder = false
		appT:add("older", {
			stop = function()
				ranOlder = true
			end,
		})
		appT:add("hang", {
			stop = function()
				coroutine.yield()
			end,
		})
		appT:start()
		local tCo = coroutine.create(function()
			appT:stop()
		end)
		coroutine.resume(tCo)
		clock:advance(24)
		assert(not appT.scope:isDead())
		clock:advance(1)
		assert(appT.scope:isDead())
		assert(not ranOlder)
		assert(#errors == 1 and string.find(errors[1], "timed out", 1, true) ~= nil)
	end)

	test("App onPlayer handles early joiners and sets isDead on leave during yield", function()
		local players = Test.MockPlayers.new()
		local early = players:add("Early", 1)
		local app = App.new({ players = players })
		local resumeEarly: (() -> ())? = nil
		local sawDeadAfterResume: boolean? = nil
		local cleanedEarly = false
		local lateSeen = false
		app:onPlayer(function(player: any, ps: Truss.Scope)
			if player == early then
				ps:add(function()
					cleanedEarly = true
				end)
				assert(not ps:isDead())
				local co = coroutine.running()
				resumeEarly = function()
					coroutine.resume(co)
				end
				coroutine.yield()
				sawDeadAfterResume = ps:isDead()
			else
				lateSeen = true
			end
		end)
		assert(resumeEarly ~= nil, "early joiner hook must run immediately")
		players:remove(early)
		assert(cleanedEarly, "playerScope must clean on PlayerRemoving")
		local resume = assert(resumeEarly)
		resume()
		assert(sawDeadAfterResume == true, "isDead must be true after player leaves")
		players:add("Late", 2)
		assert(lateSeen)
	end)

	test("App wires bindToClose callback and runs stop when invoked", function()
		local closed = false
		local hook: (() -> ())? = nil
		local app = App.new({
			bindToClose = function(fn: () -> ())
				hook = fn
			end,
		})
		app:add("svc", {
			stop = function()
				closed = true
			end,
		})
		app:start()
		local h = assert(hook)
		h()
		assert(closed and app.scope:isDead())
	end)

	test("Scope handles normal coroutine without throwing and stringifies non-string errors", function()
		local s = Scope.new()
		local outer = coroutine.running()
		s:add(outer)
		local inner = coroutine.create(function()
			s:clean()
		end)
		local ok, err = coroutine.resume(inner)
		assert(ok, tostring(err))
		local s2 = Scope.new()
		s2:add(function()
			error({ code = 500 })
		end)
		expectThrows(function()
			s2:clean()
		end, "table:")
	end)

	test("Signal wait on cancelled thread does not warn or throw", function()
		local sig = Signal.new()
		local co = coroutine.create(function()
			sig:wait()
		end)
		coroutine.resume(co)
		coroutine.close(co)
		sig:fire(123)
	end)

	test(
		"App stop skips uninitialized services after failed init or idle, and onPlayer handles kick/deferred/stopped",
		function()
			local stopped: { string } = {}
			local app1 = App.new()
			app1:add("s1", {
				stop = function()
					table.insert(stopped, "s1")
				end,
			})
			app1:add("s2", {
				init = function()
					error("boom")
				end,
				stop = function()
					table.insert(stopped, "s2")
				end,
			})
			expectThrows(function()
				app1:start()
			end, "boom")
			app1:stop()
			assert(#stopped == 0, "stop must not run after failed init")

			local appIdle = App.new()
			appIdle:add("s1", {
				stop = function()
					table.insert(stopped, "idle")
				end,
			})
			appIdle:stop()
			assert(#stopped == 0 and appIdle.scope:isDead())

			local appReady = App.new()
			appReady:onReady(function()
				error("ready_fail")
			end)
			expectThrows(function()
				appReady:start()
			end, "ready_fail")
			assert(appReady.scope:isDead())

			-- Post-kick second hook must not recreate a live scope or run
			local players = Test.MockPlayers.new()
			local appK = App.new({ players = players })
			local secondRan = false
			appK:onPlayer(function(p)
				players:remove(p)
			end)
			appK:onPlayer(function()
				secondRan = true
			end)
			players:add("Kicked", 1)
			assert(not secondRan, "second hook must not run on player removed by first hook")

			-- Deferred PlayerAdded duplicate suppression
			local addedListeners: { (any) -> () } = {}
			local fakeList: { any } = {}
			local deferredPlayers = {
				PlayerAdded = {
					Connect = function(_, fn: (any) -> ())
						table.insert(addedListeners, fn)
						return { Disconnect = function() end }
					end,
				},
				PlayerRemoving = {
					Connect = function()
						return { Disconnect = function() end }
					end,
				},
				GetPlayers = function()
					return table.clone(fakeList)
				end,
			}
			local appD = App.new({ players = deferredPlayers :: any })
			appD:onPlayer(function() end)
			local dp = { Name = "Def", UserId = 9 }
			table.insert(fakeList, dp)
			local fn2Calls = 0
			appD:onPlayer(function()
				fn2Calls += 1
			end)
			for _, l in addedListeners do
				l(dp)
			end
			assert(fn2Calls == 1, `expected 1 call under deferred PlayerAdded, got {fn2Calls}`)
			appD:stop()
			local postStopCalls = 0
			appD:onPlayer(function()
				postStopCalls += 1
			end)
			assert(postStopCalls == 0)

			-- Synchronous afterFn in App:stop does not resume running thread
			local appSync = App.new({
				after = function(_dt: number, fn: () -> ())
					fn()
					return function() end
				end,
				onError = function() end,
			})
			appSync:add("hang", {
				stop = function()
					coroutine.yield()
				end,
			})
			appSync:start()
			appSync:stop()
			assert(appSync.scope:isDead())
		end
	)

	test("Scope disposes guarded Net handles and metatable-inherited Destroy without crashing", function()
		local Net, S = Truss.Net, Truss.Schema
		local tr = Test.MockTransport.new()
		local players = Test.MockPlayers.new()
		local clock = Test.FakeClock.new(0)
		local p = players:add("P1", 1)
		local c = Net.define({
			ping = Net.rpc({ schema = S.int(), response = S.int(), rate = Net.UNLIMITED }),
		})
		local srv = c.mountServer({ transport = tr, players = players, clock = clock.now, after = clock.after })
		srv:publish()
		local cli = c.mountClient({ transport = tr:clientFor(p), after = clock.after })
		tr.dropRpc = true
		local pendingRes: any = nil
		coroutine.resume(coroutine.create(function()
			pendingRes = cli:call(c.endpoints.ping, 1)
		end))
		local protoDestroyed = false
		local Proto = {}
		function Proto:Destroy()
			protoDestroyed = true
		end
		local inherited = setmetatable({}, { __index = Proto })
		local s = Scope.new()
		s:add(inherited)
		s:add(srv)
		s:add(cli)
		s:clean()
		assert(srv.folder.Parent == nil, "server folder must be unparented on scope:clean")
		assert(pendingRes ~= nil and not pendingRes.ok and pendingRes.code == "TIMEOUT", "pending RPC must cancel")
		assert(protoDestroyed, "metatable-inherited Destroy must run")

		local bad = setmetatable({}, {
			__index = function()
				error("strict_missing")
			end,
		})
		local s2 = Scope.new()
		s2:add(bad)
		expectThrows(function()
			s2:clean()
		end, "lacks clean")
	end)

	test("Signal DEAD sentinel is frozen", function()
		local sig = Signal.new()
		sig:destroy()
		local dead = sig:connect(function() end)
		assert(table.isfrozen(dead), "DEAD connection sentinel must be frozen")
		expectThrows(function()
			dead.Connected = true
		end)
	end)

	test("App stop cleans all remaining player scopes even if one throws", function()
		local players = Test.MockPlayers.new()
		local app = App.new({ players = players })
		local cleaned = 0
		app:onPlayer(function(p, ps: Truss.Scope)
			ps:add(function()
				cleaned += 1
				if p.UserId == 1 then
					error("player1_boom")
				end
			end)
		end)
		for i = 1, 5 do
			players:add(`P{i}`, i)
		end
		app:start()
		expectThrows(function()
			app:stop()
		end, "player1_boom")
		assert(cleaned == 5, `expected all 5 player scopes cleaned, got {cleaned}`)
	end)

	test("App onPlayer snapshot skips removed players, stop mid-loop, and unsubscribed hooks", function()
		local players = Test.MockPlayers.new()
		local p1 = players:add("P1", 1)
		local p2 = players:add("P2", 2)
		local p3 = players:add("P3", 3)
		local app = App.new({ players = players })
		local seen: { Player } = {}
		app:onPlayer(function(p)
			table.insert(seen, p)
			if p == p1 then
				players:remove(p2)
			end
		end)
		assert(#seen == 2 and seen[1] == p1 and seen[2] == p3, `expected p1,p3 got {#seen}`)
		app:stop()

		-- Calling app:stop() inside initial snapshot stops iterating remaining players
		local players2 = Test.MockPlayers.new()
		local q1 = players2:add("Q1", 1)
		players2:add("Q2", 2)
		local app2 = App.new({ players = players2 })
		local seen2 = 0
		app2:onPlayer(function(p)
			seen2 += 1
			if p == q1 then
				app2:stop()
			end
		end)
		assert(seen2 == 1, `expected stop to halt onPlayer loop, got {seen2}`)

		-- Unsubscribing a sibling hook during PlayerAdded skips it
		local players3 = Test.MockPlayers.new()
		local app3 = App.new({ players = players3 })
		local siblingRan = false
		local unsubSibling: (() -> ())? = nil
		app3:onPlayer(function()
			local u = assert(unsubSibling)
			u()
		end)
		unsubSibling = app3:onPlayer(function()
			siblingRan = true
		end)
		players3:add("R1", 1)
		assert(not siblingRan, "unsubscribed sibling hook must not run")
	end)

	test(
		"App start stays stopped when stop runs in init/onReady/bindToClose, and aborts on bindToClose error",
		function()
			local log: { string } = {}
			local app1 = App.new({
				bindToClose = function()
					table.insert(log, "btc")
				end,
			})
			app1:add("a", {
				init = function()
					table.insert(log, "init:a")
					app1:stop()
				end,
				start = function()
					table.insert(log, "start:a")
				end,
			})
			app1:add("b", {
				init = function()
					table.insert(log, "init:b")
				end,
				start = function()
					table.insert(log, "start:b")
				end,
			})
			app1:onReady(function()
				table.insert(log, "ready")
			end)
			app1:start()
			assert(table.concat(log, ",") == "init:a", table.concat(log, ","))
			assert(app1.scope:isDead())

			local log2: { string } = {}
			local app2 = App.new({
				bindToClose = function()
					table.insert(log2, "btc")
				end,
			})
			app2:add("a", {
				start = function()
					table.insert(log2, "start:a")
				end,
			})
			app2:onReady(function()
				table.insert(log2, "ready")
				app2:stop()
			end)
			app2:start()
			assert(table.concat(log2, ",") == "ready", table.concat(log2, ","))
			assert(app2.scope:isDead())

			local app3 = App.new({
				bindToClose = function()
					error("btc_boom")
				end,
			})
			local cleaned3, started3 = false, false
			app3:add("a", {
				init = function(sc)
					sc:add(function()
						cleaned3 = true
					end)
				end,
				start = function()
					started3 = true
				end,
			})
			expectThrows(function()
				app3:start()
			end, "btc_boom")
			assert(cleaned3 and not started3 and app3.scope:isDead())

			-- Synchronous stop() inside bindToClose leaves app stopped and skips start/stop
			local started4, stopped4 = false, false
			local app4 = App.new({
				bindToClose = function(stopCb)
					stopCb()
				end,
			})
			app4:add("a", {
				start = function()
					started4 = true
				end,
				stop = function()
					stopped4 = true
				end,
			})
			app4:start()
			assert(not started4 and not stopped4 and app4:getState() == "stopped" and app4.scope:isDead())

			-- Calling stop() inside service A start skips both B.start and B.stop
			local log5: { string } = {}
			local app5 = App.new()
			app5:add("a", {
				start = function()
					table.insert(log5, "start:a")
					app5:stop()
				end,
				stop = function()
					table.insert(log5, "stop:a")
				end,
			})
			app5:add("b", {
				start = function()
					table.insert(log5, "start:b")
				end,
				stop = function()
					table.insert(log5, "stop:b")
				end,
			})
			app5:start()
			assert(table.concat(log5, ",") == "start:a,stop:a", table.concat(log5, ","))
		end
	)

	test("App onPlayer handles duplicate-fn double-unsubscribe and avoids O(N^2) GetPlayers", function()
		local players = Test.MockPlayers.new()
		local app = App.new({ players = players })
		local hits = 0
		local function sharedHook()
			hits += 1
		end
		local unsub1 = app:onPlayer(sharedHook)
		local unsub2 = app:onPlayer(sharedHook)
		unsub1()
		unsub1()
		players:add("P1", 1)
		assert(hits == 1, `expected second registration to stay active, got {hits}`)
		unsub2()
		players:add("P2", 2)
		assert(hits == 1)

		local getPlayersCalls = 0
		local list = { { Name = "A", UserId = 1 }, { Name = "B", UserId = 2 }, { Name = "C", UserId = 3 } }
		local countingPlayers = {
			PlayerAdded = {
				Connect = function()
					return { Disconnect = function() end }
				end,
			},
			PlayerRemoving = {
				Connect = function()
					return { Disconnect = function() end }
				end,
			},
			GetPlayers = function()
				getPlayersCalls += 1
				return table.clone(list)
			end,
		}
		local appCount = App.new({ players = countingPlayers :: any })
		appCount:onPlayer(function() end)
		assert(getPlayersCalls == 1, `expected 1 GetPlayers call with no removals, got {getPlayersCalls}`)
	end)

	test("Signal recycles runner thread safely across recursive and yielding fires", function()
		local sig = Signal.new()
		local seen: { number } = {}
		local resumed = false
		sig:connect(function(n: number)
			table.insert(seen, n)
			if n == 1 then
				sig:fire(2)
			elseif n == 3 then
				local co = coroutine.running()
				coroutine.yield()
				assert(coroutine.running() == co)
				resumed = true
			end
		end)
		sig:fire(1)
		sig:fire(3)
		sig:fire(4)
		assert(table.concat(seen, ",") == "1,2,3,4", table.concat(seen, ","))
		assert(not resumed)
	end)

	test("FakeClock.advance keeps order and never fires future timers when earlier entries are cancelled", function()
		-- Repro 1: [due=5, cancelled(3), due=2]
		local c1 = Test.FakeClock.new(0)
		local order1: { string } = {}
		c1.after(5, function()
			table.insert(order1, "t1")
		end)
		local cancel2 = c1.after(3, function()
			table.insert(order1, "t2")
		end)
		c1.after(2, function()
			table.insert(order1, "t3")
		end)
		cancel2()
		c1:advance(10)
		assert(table.concat(order1, ",") == "t3,t1", table.concat(order1, ","))

		-- Repro 2: [due=5, cancelled(3), due=2, due=9]
		local c2 = Test.FakeClock.new(0)
		local order2: { string } = {}
		c2.after(5, function()
			table.insert(order2, `t1@{c2.now()}`)
		end)
		local cancelB = c2.after(3, function()
			table.insert(order2, "t2")
		end)
		c2.after(2, function()
			table.insert(order2, `t3@{c2.now()}`)
		end)
		c2.after(9, function()
			table.insert(order2, `t4@{c2.now()}`)
		end)
		cancelB()
		c2:advance(10)
		assert(table.concat(order2, ",") == "t3@2,t1@5,t4@9", table.concat(order2, ","))

		-- Repro 3: [cancelled(1), due=2, due=999] with advance(5) must not fire due=999
		local c3 = Test.FakeClock.new(0)
		local order3: { string } = {}
		local cancelFirst = c3.after(1, function()
			table.insert(order3, "first")
		end)
		c3.after(2, function()
			table.insert(order3, "two")
		end)
		c3.after(999, function()
			table.insert(order3, "future")
		end)
		cancelFirst()
		c3:advance(5)
		assert(table.concat(order3, ",") == "two", table.concat(order3, ","))
		assert(c3.now() == 5)
	end)

	test("Signal clears handler reference on Disconnect/destroy and App clears invoked entry on unsub", function()
		local sig = Signal.new()
		local c1 = sig:connect(function() end)
		local c2 = sig:connect(function() end)
		c1:Disconnect()
		assert((c1 :: any)._handler == nil, "Disconnect must clear _handler")
		sig:destroy()
		assert((c2 :: any)._handler == nil, "destroy must clear _handler")

		local players = Test.MockPlayers.new()
		local p = players:add("P1", 1)
		local app = App.new({ players = players })
		local unsub = app:onPlayer(function() end)
		unsub()
		local entry = (app :: any)._playerScopes[p]
		assert(entry ~= nil and next(entry.invoked) == nil, "unsub must prune entry.invoked")
	end)
end
