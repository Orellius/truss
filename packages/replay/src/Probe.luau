--!strict

-- Deterministic structural `u32` FNV-1a hashing, dotted-path field diffing, and
-- Rollback / remote ingress observation probe for `truss-replay`.

local Tape = require("./Tape")

export type HashOptions = {
	read maxDepth: number?,
	read rejectNaN: boolean?,
}

export type DiffKind = "added" | "removed" | "changed"

export type FieldDiff = {
	read path: string,
	read kind: DiffKind,
	read expected: unknown?,
	read actual: unknown?,
}

export type DiffOptions = {
	read maxDepth: number?,
	read maxDiffs: number?,
	read rejectNaN: boolean?,
}

export type ProbeKind = "snapshot" | "rollback" | "ingress"

export type ProbeEvent = {
	read kind: ProbeKind,
	read simTime: number?,
	read tick: number?,
	read playerIndex: number?,
	read endpoint: string?,
	read hash: number,
	read previousHash: number?,
	read diffs: { FieldDiff }?,
}

export type SnapshotMeta = {
	read simTime: number?,
	read tick: number?,
	read baseline: unknown?,
	read hasBaseline: boolean?,
}

export type ProbeOptions = {
	read getState: (() -> unknown)?,
	read maxDepth: number?,
	read rejectNaN: boolean?,
	read onEvent: ((event: ProbeEvent) -> ())?,
	read onError: ((message: string) -> ())?,
}

export type WrapIngressOptions<P> = {
	read getPlayerIndex: ((player: P) -> number)?,
	read getTick: (() -> number)?,
	read getState: (() -> unknown)?,
}

export type RollbackSource<S> = {
	read onRollback: (self: S, callback: (rollbackTime: number) -> ()) -> () -> (),
}

export type PayloadEncoder = (endpoint: string, payload: unknown) -> (buffer | string)?

type WOpts<P> = WrapIngressOptions<P>

type Token = {}
type GetState = () -> unknown
type Payload = buffer | string
type PK = ProbeKind
type U = unknown
type N = number?
type S = string?
type Tbl = { [unknown]: unknown }
type WalkCtx = { maxD: number, maxN: number, rej: boolean, visA: { [unknown]: boolean }, visB: { [unknown]: boolean } }

local FNV_OFFSET, U32_MOD, DEF_DEPTH = 2166136261, 4294967296, 32
local KEY_RANK: { [string]: number } = { boolean = 1, number = 2, string = 3 }
local NONE = table.freeze({})
local scratch = buffer.create(8)

local function checkPos(v: number?, def: number): number
	local x = v or def
	assert(x == x and x >= 1 and x % 1 == 0, "Probe: bad bound")
	return x
end

local function mixByte(h: number, b: number): number
	local x = bit32.bxor(h, b)
	-- Exact 32-bit FNV-1a multiply (`0x01000193 = 2^24 + 403`) within f64 precision.
	return (x * 403 + bit32.lshift(x, 24)) % U32_MOD
end

local function mixRaw(h: number, s: string): number
	for i = 1, #s do
		h = mixByte(h, string.byte(s, i))
	end
	return h
end

local function mixU32(h: number, tag: number, v: number): number
	buffer.writeu32(scratch, 0, v % U32_MOD)
	return mixRaw(mixByte(h, tag), buffer.readstring(scratch, 0, 4))
end

local function mixNum(h: number, v: number, rej: boolean): number
	if v ~= v then
		assert(not rej, "Probe: NaN disallowed")
		return mixByte(h, 0x03)
	end
	buffer.writef64(scratch, 0, v)
	return mixRaw(mixByte(h, 0x02), buffer.readstring(scratch, 0, 8))
end

local function mixTuple(h: number, rej: boolean, ...: number): number
	for i = 1, select("#", ...) do
		h = mixNum(h, select(i, ...), rej)
	end
	return h
end

local function keyRank(k: unknown): number
	local r = KEY_RANK[type(k)]
	assert(r ~= nil and (r ~= 2 or k == k), `Probe: bad key '{typeof(k)}'`)
	return r
end

local function compareKeys(a: unknown, b: unknown): boolean
	local ra, rb = keyRank(a), keyRank(b)
	if ra ~= rb then
		return ra < rb
	elseif ra == 1 then
		return (not (a :: boolean)) and (b :: boolean)
	elseif ra == 3 then
		return (a :: string) < (b :: string)
	end
	return (a :: number) < (b :: number)
end

local function sortedKeys(tA: { [unknown]: unknown }, tB: { [unknown]: unknown }?): { unknown }
	local keys: { unknown } = {}
	for k in tA do
		keyRank(k)
		keys[#keys + 1] = k
	end
	if tB ~= nil then
		for k in tB do
			if rawget(tA, k) == nil then
				keyRank(k)
				keys[#keys + 1] = k
			end
		end
	end
	table.sort(keys, compareKeys)
	return keys
end

local function hashValue(h: number, val: unknown, d: number, ctx: WalkCtx): number
	local k = typeof(val)
	if k == "nil" then
		return mixByte(h, 0x00)
	elseif k == "boolean" then
		return mixByte(mixByte(h, 0x01), if val then 1 else 0)
	elseif k == "number" then
		return mixNum(h, val :: number, ctx.rej)
	elseif k == "string" or k == "buffer" then
		local s = if k == "string" then val :: string else buffer.tostring(val :: buffer)
		return mixRaw(mixU32(h, if k == "string" then 0x04 else 0x05, #s), s)
	elseif k == "Vector3" then
		local v = val :: Vector3
		return mixTuple(mixByte(h, 0x06), ctx.rej, v.X, v.Y, v.Z)
	elseif k == "CFrame" then
		return mixTuple(mixByte(h, 0x07), ctx.rej, (val :: CFrame):GetComponents())
	elseif k == "table" then
		assert(d <= ctx.maxD and not ctx.visA[val], `Probe: maxDepth {ctx.maxD} or cyclic table`)
		ctx.visA[val] = true
		local tbl = val :: { [unknown]: unknown }
		local keys = sortedKeys(tbl, nil)
		h = mixU32(h, 0x08, #keys)
		for _, key in keys do
			local hk: unknown = if type(key) == "number" and key == 0 then 0 else key
			h = hashValue(hashValue(h, hk, d + 1, ctx), rawget(tbl, key), d + 1, ctx)
		end
		ctx.visA[val] = nil
		return mixByte(h, 0xFF)
	end
	error(`Probe: unsupported type '{k}'`, 3)
end

local function numEq(a: number, b: number, rej: boolean): boolean
	if a ~= a or b ~= b then
		assert(not rej, "Probe: NaN disallowed")
		return a ~= a and b ~= b
	end
	return a == b and (a ~= 0 or (1 / a) == (1 / b))
end

local function listEq(a: { number }, b: { number }, rej: boolean): boolean
	for i, v in a do
		if not numEq(v, b[i], rej) then
			return false
		end
	end
	return true
end

local function valEq(a: unknown, b: unknown, rej: boolean): boolean
	local k = typeof(a)
	if k ~= typeof(b) then
		return false
	elseif k == "nil" or k == "boolean" or k == "string" then
		return a == b
	elseif k == "number" then
		return numEq(a :: number, b :: number, rej)
	elseif k == "buffer" then
		return buffer.tostring(a :: buffer) == buffer.tostring(b :: buffer)
	elseif k == "Vector3" then
		local va, vb = a :: Vector3, b :: Vector3
		return listEq({ va.X, va.Y, va.Z }, { vb.X, vb.Y, vb.Z }, rej)
	elseif k == "CFrame" then
		return listEq({ (a :: CFrame):GetComponents() }, { (b :: CFrame):GetComponents() }, rej)
	end
	error(`Probe: unsupported type '{k}'`, 3)
end

local function addDiff(out: { FieldDiff }, path: string, kind: DiffKind, exp: unknown?, act: unknown?)
	out[#out + 1] = table.freeze({ path = path, kind = kind, expected = exp, actual = act })
end

local function collectDiffs(out: { FieldDiff }, pfx: string, exp: unknown, act: unknown, d: number, ctx: WalkCtx)
	if #out >= ctx.maxN then
		return
	elseif type(exp) ~= "table" or type(act) ~= "table" then
		if not valEq(exp, act, ctx.rej) then
			addDiff(out, if pfx == "" then "<root>" else pfx, "changed", exp, act)
		end
		return
	end
	assert(d <= ctx.maxD and not ctx.visA[exp] and not ctx.visB[act], `Probe: maxDepth {ctx.maxD} or cyclic table`)
	ctx.visA[exp], ctx.visB[act] = true, true
	local tA, tB = exp :: { [unknown]: unknown }, act :: { [unknown]: unknown }
	for _, k in sortedKeys(tA, tB) do
		if #out >= ctx.maxN then
			break
		end
		local cp = if pfx == "" then tostring(k) else `{pfx}.{tostring(k)}`
		local a, b = rawget(tA, k), rawget(tB, k)
		if a ~= nil and b == nil then
			addDiff(out, cp, "removed", a, nil)
		elseif a == nil and b ~= nil then
			addDiff(out, cp, "added", nil, b)
		else
			collectDiffs(out, cp, a, b, d + 1, ctx)
		end
	end
	ctx.visA[exp], ctx.visB[act] = nil, nil
end

local function cloneVal(val: unknown): unknown
	local k = typeof(val)
	if k == "buffer" then
		return buffer.fromstring(buffer.tostring(val :: buffer))
	elseif k ~= "table" then
		return val
	end
	local out: { [unknown]: unknown } = {}
	for key, v in val :: { [unknown]: unknown } do
		out[key] = cloneVal(v)
	end
	return out
end

type ProbeFields = {
	_getState: GetState?,
	_hOpts: HashOptions,
	_onErr: (message: string) -> (),
	_listeners: { [Token]: (event: ProbeEvent) -> () },
	_last: unknown,
	_lastH: number?,
	_lastEv: ProbeEvent?,
	_rec: Tape.Recorder?,
	_enc: PayloadEncoder?,
	_clean: { [() -> ()]: boolean },
	_dead: boolean?,
}

local Probe = {}
Probe.__index = Probe

export type Probe = typeof(setmetatable({} :: ProbeFields, Probe))

type HOpts = { read maxDepth: number?, read rejectNaN: boolean? }

local function walkCtx(opts: HOpts?, n: number): WalkCtx
	local o: HOpts = opts or {}
	return { maxD = checkPos(o.maxDepth, DEF_DEPTH), maxN = n, rej = o.rejectNaN == true, visA = {}, visB = {} }
end

function Probe.hash(value: unknown, options: HashOptions?): number
	return hashValue(FNV_OFFSET, value, 1, walkCtx(options, 0))
end

function Probe.diff(expected: unknown, actual: unknown, options: DiffOptions?): { FieldDiff }
	local maxN = if options and options.maxDiffs ~= nil then checkPos(options.maxDiffs, 1) else math.huge
	local out: { FieldDiff } = {}
	collectDiffs(out, "", expected, actual, 1, walkCtx(options, maxN))
	return out
end

function Probe.new(options: ProbeOptions?): Probe
	local o: ProbeOptions = options or {}
	local fields: ProbeFields = {
		_getState = o.getState,
		_hOpts = { maxDepth = checkPos(o.maxDepth, DEF_DEPTH), rejectNaN = o.rejectNaN == true },
		_onErr = o.onError or warn,
		_listeners = {},
		_last = NONE,
		_clean = {},
	}
	local self = setmetatable(fields, Probe)
	if o.onEvent ~= nil then
		self:subscribe(o.onEvent)
	end
	return self
end

local function emit(self: Probe, k: PK, v: U, b: U, t: N, tk: N, p: N, ep: S): ProbeEvent
	assert(not self._dead, "Probe: destroyed")
	local h = Probe.hash(v, self._hOpts)
	local diffs = if b ~= NONE then Probe.diff(b, v, self._hOpts) else nil
	local ev: ProbeEvent = {
		kind = k,
		simTime = t,
		tick = tk,
		playerIndex = p,
		endpoint = ep,
		hash = h,
		previousHash = self._lastH,
		diffs = diffs,
	}
	self._last, self._lastH, self._lastEv = cloneVal(v), h, table.freeze(ev)
	for tok, cb in table.clone(self._listeners) do
		if not self._dead and self._listeners[tok] == cb then
			local ok, err = pcall(cb, ev)
			if not ok then
				self._onErr(`Probe: {err}`)
			end
		end
	end
	return ev
end

local function pick(self: Probe, val: U, fb: U): U
	return if val ~= nil then val elseif self._getState ~= nil then self._getState() else fb
end

function Probe.subscribe(self: Probe, listener: (event: ProbeEvent) -> ()): () -> ()
	assert(not self._dead, "Probe: destroyed")
	local tok: Token = {}
	self._listeners[tok] = listener
	return function()
		self._listeners[tok] = nil
	end
end

function Probe.snapshot(self: Probe, state: unknown?, meta: SnapshotMeta?): ProbeEvent
	local m: SnapshotMeta = meta or {}
	local base = if m.hasBaseline or (m.hasBaseline == nil and m.baseline ~= nil) then m.baseline else self._last
	return emit(self, "snapshot", pick(self, state, nil), base, m.simTime, m.tick)
end

function Probe.onRollback(self: Probe, t: number, cur: unknown?, exp: unknown?): ProbeEvent
	assert(type(t) == "number" and t == t and math.abs(t) < math.huge, "Probe: bad rollback")
	return emit(self, "rollback", pick(self, cur, nil), if exp ~= nil then exp else self._last, t)
end

function Probe.onIngress(self: Probe, ep: string, pIdx: number, pl: unknown, st: unknown?, tk: number?): ProbeEvent
	assert(type(ep) == "string" and #ep > 0, "Probe: bad ingress")
	local ev = emit(self, "ingress", pick(self, st, pl), self._last, nil, tk, pIdx, ep)
	if self._rec ~= nil then
		local isRaw = typeof(pl) == "buffer" or type(pl) == "string"
		local raw: Payload? = if self._enc ~= nil then self._enc(ep, pl) elseif isRaw then pl :: Payload else nil
		self._rec:append(tk or 0, pIdx, ep, raw, ev.hash)
	end
	return ev
end

function Probe.wrapIngress<P, T, R...>(self: Probe, ep: string, fn: (P, T) -> R..., opts: WOpts<P>?): (P, T) -> R...
	assert(not self._dead, "Probe: destroyed")
	local o: WOpts<P> = opts or {}
	local gp, gs, gt = o.getPlayerIndex, o.getState, o.getTick
	local function finish(p: P, d: T, ...: R...): R...
		if not self._dead then
			self:onIngress(ep, if gp then gp(p) else 0, d, if gs then gs() else nil, if gt then gt() else nil)
		end
		return ...
	end
	return function(p: P, d: T): R...
		return finish(p, d, fn(p, d))
	end
end

function Probe.attachRollback<S>(self: Probe, target: S & RollbackSource<S>, gs: GetState?): () -> ()
	assert(not self._dead, "Probe: destroyed")
	local unsub = target:onRollback(function(rt: number)
		if not self._dead then
			self:onRollback(rt, if gs ~= nil then gs() else nil)
		end
	end)
	self._clean[unsub] = true
	return function()
		self._clean[unsub] = nil
		unsub()
	end
end

function Probe.attachRecorder(self: Probe, recorder: Tape.Recorder?, encoder: PayloadEncoder?)
	assert(not self._dead, "Probe: destroyed")
	self._rec, self._enc = recorder, encoder
end

function Probe.last(self: Probe): ProbeEvent?
	return self._lastEv
end

function Probe.destroy(self: Probe)
	if self._dead then
		return
	end
	self._dead = true
	for fn in table.clone(self._clean) do
		pcall(fn)
	end
	table.clear(self._clean)
	table.clear(self._listeners)
	self._last, self._lastH, self._lastEv, self._rec, self._enc = NONE, nil, nil, nil, nil
end

return table.freeze(Probe)
