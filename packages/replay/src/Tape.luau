--!strict

-- Versioned compact binary tape encoder/decoder (`TRSP` v1) using Luau `buffer`.

export type TapeRecord = {
	read tick: number,
	read playerIndex: number,
	read eventId: number,
	read event: string,
	read stateHash: number,
	read payload: buffer,
}

export type TapeRecordInput = {
	read tick: number,
	read playerIndex: number,
	read eventId: number?,
	read event: string?,
	read stateHash: number?,
	read payload: (buffer | string)?,
}

export type TapeData = {
	read version: number,
	read flags: number,
	read seed: number,
	read tickRate: number,
	read events: { string },
	read records: { TapeRecord },
}

export type TapeInput = {
	read seed: number?,
	read tickRate: number?,
	read events: { read [number]: string }?,
	read records: { read [number]: TapeRecordInput },
}

export type RecorderOptions = {
	read seed: number?,
	read tickRate: number?,
	read maxRecords: number?,
	read maxBytes: number?,
	read initialCapacity: number?,
}

export type DecodeOptions = {
	read maxRecords: number?,
	read maxBytes: number?,
	read maxEventNameBytes: number?,
	read maxPayloadBytes: number?,
}

type Payload = buffer | string

local MAGIC, VERSION, HDR_SZ, REC_SZ = "TRSP", 1, 24, 16
local MAX_NAME, MAX_PAY, U16_MAX, U32_MAX = 256, 1024 * 1024, 65535, 4294967295

local function isUInt(v: unknown, minV: number, maxV: number): boolean
	return type(v) == "number" and v == v and v >= minV and v <= maxV and v % 1 == 0
end

local function bound(v: number?, def: number, minV: number, maxV: number): number
	local x = v or def
	assert(isUInt(x, minV, maxV), "Tape: bound out of range")
	return x
end

local function makeTape(sd: number, rt: number, ev: { string }, recs: { TapeRecord }): TapeData
	local td: TapeData = { version = VERSION, flags = 0, seed = sd, tickRate = rt, events = ev, records = recs }
	return table.freeze(td)
end

type RecorderFields = {
	_seed: number,
	_tickRate: number,
	_maxRecords: number,
	_maxBytes: number,
	_events: { string },
	_eventIds: { [string]: number },
	_dictBytes: number,
	_count: number,
	_buf: buffer,
	_len: number,
	_done: boolean?,
}

local Recorder = {}
Recorder.__index = Recorder

export type Recorder = typeof(setmetatable({} :: RecorderFields, Recorder))

function Recorder.new(options: RecorderOptions?): Recorder
	local c: RecorderOptions = options or {}
	local fields: RecorderFields = {
		_seed = bound(c.seed, 0, 0, U32_MAX),
		_tickRate = bound(c.tickRate, 60, 0, U16_MAX),
		_maxRecords = bound(c.maxRecords, 1000000, 0, U32_MAX),
		_maxBytes = bound(c.maxBytes, 64 * 1024 * 1024, HDR_SZ, U32_MAX),
		_events = {},
		_eventIds = {},
		_dictBytes = 0,
		_count = 0,
		_buf = buffer.create(bound(c.initialCapacity, 256, 16, U32_MAX)),
		_len = 0,
	}
	return setmetatable(fields, Recorder)
end

local function commitEvent(self: Recorder, name: string, extra: number): number
	assert(type(name) == "string" and #name >= 1 and #name <= MAX_NAME, "Tape: bad eventName")
	local id = self._eventIds[name]
	if id ~= nil then
		assert(self:byteLength() + extra <= self._maxBytes, "Tape: maxBytes")
		return id
	end
	local delta = 2 + #name
	assert(#self._events < U16_MAX and self:byteLength() + delta + extra <= self._maxBytes, "Tape: dict/bytes")
	id = #self._events + 1
	self._events[id], self._eventIds[name] = name, id
	self._dictBytes += delta
	return id
end

function Recorder.append(self: Recorder, t: number, pIdx: number, ev: string, data: Payload?, h: number?): number
	assert(not self._done, "Tape: finished")
	local hash = h or 0
	assert(isUInt(t, 0, U32_MAX) and isUInt(pIdx, 0, U16_MAX) and isUInt(hash, 0, U32_MAX), "Tape: bad args")
	assert(self._count + 1 <= self._maxRecords, "Tape: maxRecords")
	local isStr, isBuf = type(data) == "string", typeof(data) == "buffer"
	local pLen = if isStr then #(data :: string) elseif isBuf then buffer.len(data :: buffer) else 0
	assert((data == nil or isStr or isBuf) and pLen <= MAX_PAY, "Tape: bad payload")

	local needed = self._len + REC_SZ + pLen
	if needed > buffer.len(self._buf) then
		local grown = buffer.create(math.max(buffer.len(self._buf) * 2, needed))
		buffer.copy(grown, 0, self._buf, 0, self._len)
		self._buf = grown
	end
	local evId = commitEvent(self, ev, REC_SZ + pLen)
	local off, buf = self._len, self._buf
	buffer.writeu32(buf, off, t)
	buffer.writeu16(buf, off + 4, pIdx)
	buffer.writeu16(buf, off + 6, evId)
	buffer.writeu32(buf, off + 8, hash)
	buffer.writeu32(buf, off + 12, pLen)
	if isStr then
		buffer.writestring(buf, off + REC_SZ, data :: string)
	elseif isBuf then
		buffer.copy(buf, off + REC_SZ, data :: buffer, 0, pLen)
	end
	self._len, self._count = needed, self._count + 1
	return evId
end

function Recorder.recordCount(self: Recorder): number
	return self._count
end

function Recorder.byteLength(self: Recorder): number
	return HDR_SZ + self._dictBytes + self._len
end

function Recorder.toBuffer(self: Recorder): buffer
	local out = buffer.create(self:byteLength())
	-- flags (offset 6) and reserved (offset 20) stay 0 in `buffer.create` zero-initialized storage.
	buffer.writestring(out, 0, MAGIC)
	buffer.writeu16(out, 4, VERSION)
	buffer.writeu32(out, 8, self._seed)
	buffer.writeu16(out, 12, self._tickRate)
	buffer.writeu16(out, 14, #self._events)
	buffer.writeu32(out, 16, self._count)
	local off = HDR_SZ
	for _, name in self._events do
		buffer.writeu16(out, off, #name)
		buffer.writestring(out, off + 2, name)
		off += 2 + #name
	end
	buffer.copy(out, off, self._buf, 0, self._len)
	return out
end

function Recorder.toString(self: Recorder): string
	return buffer.tostring(self:toBuffer())
end

function Recorder.finish(self: Recorder): buffer
	self._done = true
	return self:toBuffer()
end

local Tape = {
	MAGIC = MAGIC,
	VERSION = VERSION,
	HEADER_SIZE = HDR_SZ,
	RECORD_HEADER_SIZE = REC_SZ,
	Recorder = table.freeze(Recorder),
}

function Tape.tryDecode(input: buffer | string, options: DecodeOptions?): (boolean, TapeData | string)
	local c: DecodeOptions = options or {}
	local maxR, maxB = bound(c.maxRecords, 1000000, 0, U32_MAX), bound(c.maxBytes, 64 * 1024 * 1024, HDR_SZ, U32_MAX)
	local maxN, maxP = bound(c.maxEventNameBytes, MAX_NAME, 1, U16_MAX), bound(c.maxPayloadBytes, MAX_PAY, 0, U32_MAX)
	local isS = type(input) == "string"
	if (not isS and typeof(input) ~= "buffer") or (isS and #(input :: string) > maxB) then
		return false, "Tape: invalid input or size"
	end
	local buf = if isS then buffer.fromstring(input :: string) else input :: buffer
	local total = buffer.len(buf)
	if total > maxB or total < HDR_SZ or buffer.readstring(buf, 0, 4) ~= MAGIC then
		return false, "Tape: invalid length or magic"
	end
	local ru16, ru32 = buffer.readu16, buffer.readu32
	local ver, flg, seed, rate = ru16(buf, 4), ru16(buf, 6), ru32(buf, 8), ru16(buf, 12)
	local evCount, recCount, rsv = ru16(buf, 14), ru32(buf, 16), ru32(buf, 20)
	if ver ~= VERSION or flg ~= 0 or rsv ~= 0 or recCount > maxR then
		return false, "Tape: bad header or recordCount"
	end

	local off, events, seen = HDR_SZ, {} :: { string }, {} :: { [string]: boolean }
	for i = 1, evCount do
		if total - off < 2 then
			return false, "Tape: truncated event"
		end
		local nLen = ru16(buf, off)
		off += 2
		if nLen < 1 or nLen > maxN or total - off < nLen then
			return false, "Tape: invalid event name"
		end
		local name = buffer.readstring(buf, off, nLen)
		off += nLen
		if seen[name] then
			return false, `Tape: dup event '{name}'`
		end
		seen[name], events[i] = true, name
	end
	if recCount * REC_SZ > total - off then
		return false, "Tape: truncated records"
	end

	local records: { TapeRecord } = {}
	for i = 1, recCount do
		if total - off < REC_SZ then
			return false, `Tape: truncated record {i}`
		end
		local t, pIdx, evId, h, pLen =
			ru32(buf, off), ru16(buf, off + 4), ru16(buf, off + 6), ru32(buf, off + 8), ru32(buf, off + 12)
		off += REC_SZ
		if evId < 1 or evId > evCount or pLen > maxP or total - off < pLen then
			return false, `Tape: bad record {i}`
		end
		local payload = buffer.create(pLen)
		buffer.copy(payload, 0, buf, off, pLen)
		off += pLen
		local rec: TapeRecord =
			{ tick = t, playerIndex = pIdx, eventId = evId, event = events[evId], stateHash = h, payload = payload }
		records[i] = table.freeze(rec)
	end
	if off ~= total then
		return false, "Tape: trailing bytes"
	end
	return true, makeTape(seed, rate, table.freeze(events), table.freeze(records))
end

function Tape.decode(input: buffer | string, options: DecodeOptions?): TapeData
	local ok, res = Tape.tryDecode(input, options)
	assert(ok, res :: string)
	return res :: TapeData
end

local function seqLen(tbl: unknown, msg: string): number
	assert(type(tbl) == "table", msg)
	local n, count = #(tbl :: { unknown }), 0
	for _ in tbl :: { unknown } do
		count += 1
	end
	assert(count == n, msg)
	return n
end

function Tape.encode(data: TapeData | TapeInput, options: RecorderOptions?): buffer
	assert(type(data) == "table", "Tape.encode: bad tape")
	local o: RecorderOptions = options or {}
	local rec = Recorder.new(o)
	rec._seed, rec._tickRate =
		bound(o.seed or data.seed, 0, 0, U32_MAX), bound(o.tickRate or data.tickRate, 60, 0, U16_MAX)
	if data.events ~= nil then
		for i = 1, seqLen(data.events, "Tape.encode: bad events") do
			assert(commitEvent(rec, (data.events :: { read [number]: string })[i], 0) == i, "Tape.encode: bad events")
		end
	end
	for i = 1, seqLen(data.records, "Tape.encode: bad records") do
		local r = data.records[i]
		assert(type(r) == "table", `Tape.encode: bad record {i}`)
		local id = r.eventId
		local name = r.event or (if type(id) == "number" then rec._events[id] else nil)
		assert(name ~= nil, `Tape.encode: missing event at {i}`)
		local assigned = rec:append(r.tick, r.playerIndex, name, r.payload, r.stateHash)
		assert(id == nil or assigned == id, `Tape.encode: bad id {i}`)
	end
	return rec:finish()
end

function Tape.withRecords(base: TapeData, records: { TapeRecord }): TapeData
	return makeTape(base.seed, base.tickRate, base.events, table.freeze(table.clone(records)))
end

return table.freeze(Tape)
