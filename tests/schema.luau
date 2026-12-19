--!strict

local roblox = require("@lune/roblox")
local Truss = require("../packages/core/src")
local S = Truss.Schema

local function expectThrows(fn: () -> ())
	local ok = pcall(fn)
	assert(not ok, "expected throw")
end

return function(test: (string, () -> ()) -> ())
	test("Schema does not expose anyTable", function()
		assert((S :: any).anyTable == nil)
	end)

	test("void, bool, literal, oneOf", function()
		assert(S.void().check(nil))
		assert(not S.void().check(false))
		assert(S.bool().check(true) and not S.bool().check(1))
		assert(S.literal("ok").check("ok") and not S.literal("ok").check("no"))
		expectThrows(function()
			S.literal(0 / 0)
		end)
		local pick = S.oneOf({ "a", "b" })
		assert(pick.check("a") and pick.check("b") and not pick.check("c") and not pick.check(nil))
	end)

	test("number rejects NaN and inf by default and enforces bounds", function()
		local n = S.number({ min = 0, max = 10 })
		assert(n.check(0) and n.check(5.5) and n.check(10))
		assert(not n.check(0 / 0) and not n.check(math.huge) and not n.check(-math.huge))
		assert(not n.check(-0.1) and not n.check(10.1) and not n.check("5"))
		assert(S.number({ allowNonFinite = true }).check(math.huge))
	end)

	test("int rejects non-finite, fractional, and out-of-range", function()
		local i = S.int(1, 5)
		assert(i.check(1) and i.check(5))
		assert(not i.check(1.5) and not i.check(0) and not i.check(6))
		assert(not i.check(0 / 0) and not i.check(math.huge))
	end)

	test("string default max 256, utf8, rawBytes, finite max guard, and key", function()
		local st = S.string()
		assert(st.check(string.rep("a", 256)))
		assert(not st.check(string.rep("a", 257)))
		assert(st.check("שלום"))
		assert(not st.check("\255\254"))
		assert(S.string({ rawBytes = true }).check("\255\254"))
		expectThrows(function()
			S.string({ max = math.huge })
		end)
		local k = S.key()
		assert(
			k.check("sword_01-a") and not k.check("") and not k.check("bad space") and not k.check(string.rep("a", 33))
		)
	end)

	test("vec3, cframe, buffer, and instance", function()
		local V3 = (roblox :: any).Vector3
		local CF = (roblox :: any).CFrame
		local Inst = (roblox :: any).Instance
		local vs = S.vec3({ maxMagnitude = 10 })
		assert(vs.check(V3.new(1, 2, 2)))
		assert(not vs.check(V3.new(0 / 0, 0, 0)))
		assert(not vs.check(V3.new(math.huge, 0, 0)))
		assert(not vs.check(V3.new(100, 0, 0)))
		assert(not vs.check({ X = 1, Y = 2, Z = 3 }))
		assert(not vs.check(nil))
		assert(not vs.check(123))
		assert(not vs.check(true))
		assert(not vs.check(buffer.create(1)))
		assert(not vs.check(function() end))

		local cfs = S.cframe({ maxPosition = 10 })
		assert(cfs.check(CF.new(1, 2, 3)))
		assert(not cfs.check(CF.new(0 / 0, 0, 0)))
		assert(not cfs.check(CF.new(0, 50, 0)))

		local bs = S.buffer({ min = 2, max = 4 })
		assert(bs.check(buffer.create(2)) and not bs.check(buffer.create(1)) and not bs.check(buffer.create(5)))

		local root = Inst.new("Folder")
		local child = Inst.new("Part")
		child.Parent = root
		local outside = Inst.new("Part")
		local is = S.instance("BasePart", root)
		assert(is.check(child))
		assert(not is.check(outside))
		assert(not is.check(root))
		assert(not is.check("Part"))
	end)

	test("optional, nullable, struct, array, map, depth/nodes, and cycles", function()
		assert(S.optional(S.int()).check(nil) and S.optional(S.int()).check(3) and not S.optional(S.int()).check("x"))
		assert(S.nullable(S.bool()).check(nil) and S.nullable(S.bool()).check(false))

		local arr = S.array(S.int(), { max = 5 })
		assert(arr.check({ 1, 2, 3 }))
		assert(not arr.check({ [1] = 1, [3] = 3 }))
		assert(not arr.check({ [0] = 1 }))
		assert(not arr.check({ a = 1 }))
		assert(not arr.check(setmetatable({ 1 }, {})))

		local st = S.struct({ id = S.key(), qty = S.int(1, 9), tag = S.optional(S.string()) })
		assert(st.check({ id = "sword", qty = 2 }))
		assert(not st.check({ id = "sword", qty = 2, extra = true }))
		assert(not st.check({ id = "sword" }))
		assert(not st.check(setmetatable({ id = "sword", qty = 2 }, { __metatable = false })))

		local mp = S.map(S.key(), S.int(0, 10), { max = 2 })
		assert(mp.check({ a = 1, b = 2 }))
		assert(not mp.check({ a = 1, b = 2, c = 3 }))
		assert(not mp.check({ ["bad key"] = 1 }))
		assert(not mp.check({ a = 99 }))

		-- maxDepth default 8
		local nested = S.array(S.int(), { maxDepth = 1 })
		assert(nested.check({ 1 }))
		local deepSchema = S.struct({ a = S.struct({ b = S.struct({ c = S.int() }) }) }, { maxDepth = 2 })
		assert(not deepSchema.check({ a = { b = { c = 1 } } }))

		-- maxNodes across siblings
		local wide = S.array(S.array(S.int()), { maxNodes = 6 })
		assert(not wide.check({ { 1, 2 }, { 3, 4 }, { 5, 6 } }))

		-- cyclic table fails cleanly via maxDepth/maxNodes
		local cyc: any = {}
		cyc.self = cyc
		local selfStruct = S.struct({ self = S.struct({}) })
		assert(not selfStruct.check(cyc))
	end)

	test("union, refine, and codec", function()
		local u = S.union({ S.int(), S.bool() })
		assert(u.check(5) and u.check(true) and not u.check("hi"))

		local even = S.refine(S.int(), function(n: number)
			return n % 2 == 0
		end, "must be even")
		assert(even.check(4))
		local ok, reason = even.check(3)
		assert(not ok and reason == "must be even")

		local upper = S.codec(S.string({ max = 16 }), function(raw: string)
			return true, string.upper(raw)
		end, function(val: string)
			return string.lower(val)
		end)
		local cok, decoded = upper.check("abc")
		assert(cok and decoded == "ABC")
		assert(upper.encode ~= nil and upper.encode("XYZ") == "xyz")

		-- S.map preserves decoded codec output
		local mp = S.map(S.key(), upper)
		local mok, mval = mp.check({ a = "hi" })
		assert(mok and (mval :: { [string]: string }).a == "HI")

		-- Nested schemas respect raised outer maxNodes / maxDepth
		local bigArr = S.array(S.struct({ x = S.int() }), { maxNodes = 1000 })
		local items = {}
		for i = 1, 100 do
			items[i] = { x = i }
		end
		assert(bigArr.check(items))

		-- Oversized string fails length before UTF-8 check
		local okLen, errLen = S.string({ max = 4 }).check("\255\254\255\254\255")
		assert(not okLen and string.find(tostring(errLen), "len", 1, true) ~= nil, tostring(errLen))
	end)

	test("Schema.map handles overlapping key codecs, rejects nil/NaN/duplicate keys, and stops early on max", function()
		-- Bijective swap a <-> b must not clobber entries regardless of hash order
		local swap = S.codec(S.string({ max = 8 }), function(raw: string)
			if raw == "a" then
				return true, "b"
			elseif raw == "b" then
				return true, "a"
			end
			return true, raw
		end, function(v: string)
			return v
		end)
		local swapMap = S.map(swap, S.int())
		local ok, res = swapMap.check({ a = 1, b = 2 })
		assert(ok, tostring(res))
		local out = res :: { [string]: number }
		assert(out.a == 2 and out.b == 1, `expected a=2,b=1 got a={out.a},b={out.b}`)

		-- nil decoded key fails cleanly without throwing
		local nilKey = S.codec(S.string(), function()
			return true, nil :: any
		end, function()
			return ""
		end)
		local okNil, errNil = S.map(nilKey, S.int()).check({ a = 1 })
		assert(not okNil and string.find(tostring(errNil), "key", 1, true) ~= nil)

		-- NaN decoded key fails cleanly without throwing
		local nanKey = S.codec(S.string(), function()
			return true, 0 / 0
		end, function()
			return ""
		end)
		local okNan = S.map(nanKey, S.int()).check({ a = 1 })
		assert(not okNan)

		-- Duplicate decoded key (including when value codec returns nil) is rejected
		local constKey = S.codec(S.string(), function()
			return true, "same"
		end, function()
			return ""
		end)
		assert(not S.map(constKey, S.int()).check({ a = 1, b = 2 }))
		local nilVal = S.codec(S.int(), function()
			return true, nil :: any
		end, function()
			return 0
		end)
		assert(not S.map(constKey, nilVal).check({ a = 1, b = 2 }))

		-- Early exit on max even under raised maxNodes
		local keyChecks = 0
		local countedKey = S.refine(S.string(), function()
			keyChecks += 1
			return true
		end)
		local bounded = S.map(countedKey, S.int(), { max = 2, maxNodes = 500 })
		local big: { [string]: number } = {}
		for i = 1, 50 do
			big[`k{i}`] = i
		end
		local okBig, errBig = bounded.check(big)
		assert(not okBig and string.find(tostring(errBig), "len", 1, true) ~= nil, tostring(errBig))
		assert(keyChecks <= 2, `expected <= 2 key checks before max exit, got {keyChecks}`)

		-- Nested values advance maxNodes inside S.map
		local nestedMap = S.map(S.string(), S.array(S.int()), { max = 20, maxNodes = 6 })
		assert(not nestedMap.check({ a = { 1, 2 }, b = { 3, 4 }, c = { 5, 6 } }))

		-- pred evaluates its test callback exactly once per check
		local eqCalls = 0
		local mt = {
			__eq = function()
				eqCalls += 1
				return true
			end,
		}
		local a, b = setmetatable({}, mt), setmetatable({}, mt)
		local lit = S.literal(a)
		eqCalls = 0
		assert(lit.check(b))
		assert(eqCalls == 1, `expected pred to call test once, got {eqCalls}`)
	end)

	test("Schema.struct clones fields and rejects invalid entries eagerly in struct/union", function()
		local fields: { [string]: any } = { a = S.int() }
		local schema = S.struct(fields)
		fields.extra = S.int()
		assert(not schema.check({ a = 1, extra = "NOT_AN_INT" }))

		expectThrows(function()
			S.struct({ bad = 123 } :: any)
		end)
		expectThrows(function()
			S.union({ 123 } :: any)
		end)
		expectThrows(function()
			S.union({} :: any)
		end)
		expectThrows(function()
			S.union({ S.int(), bad = S.int() } :: any)
		end)
	end)
end
