--!strict

-- Deterministic offline replay runner and delta-debugging (`ddmin`) input
-- shrinker for `truss-replay`.

local Probe = require("./Probe")
local Tape = require("./Tape")

export type TapeSource = Tape.TapeData | buffer | string

export type ReplayDriver = {
	read reset: ((seed: number, tickRate: number) -> ())?,
	read apply: (record: Tape.TapeRecord, index: number) -> (),
	read stepTick: ((tick: number) -> ())?,
	read getState: () -> unknown,
}

export type ExpectedStateSource = { [number]: unknown } | (index: number, record: Tape.TapeRecord) -> unknown

export type ReplayOptions = {
	read verifyHashes: boolean?,
	read stopOnMismatch: boolean?,
	read maxDepth: number?,
	read rejectNaN: boolean?,
	read expectedStates: ExpectedStateSource?,
	read baselineDriver: ReplayDriver?,
	read probe: Probe.Probe?,
}

export type ReplayMismatch = {
	read recordIndex: number,
	read tick: number,
	read playerIndex: number,
	read eventId: number,
	read event: string,
	read expectedHash: number,
	read actualHash: number,
	read diffs: { Probe.FieldDiff }?,
}

export type ReplayResult = {
	read ok: boolean,
	read replayedRecords: number,
	read finalHash: number,
	read finalState: unknown,
	read mismatch: ReplayMismatch?,
	read mismatches: { ReplayMismatch },
}

export type ShrinkOptions = {
	read maxAttempts: number?,
}

export type ShrinkResult = {
	read reproduced: boolean,
	read hitLimit: boolean,
	read tape: Tape.TapeData,
	read encoded: buffer,
	read attempts: number,
	read originalCount: number,
	read shrunkCount: number,
}

local function resolveTape(src: TapeSource): Tape.TapeData
	if typeof(src) == "buffer" or type(src) == "string" then
		return Tape.decode(src)
	end
	local ok = type(src) == "table" and type(src.seed) == "number" and type(src.tickRate) == "number"
	assert(ok and type(src.records) == "table" and type(src.events) == "table", "Runner: bad tape")
	return src
end

local function stepDrivers(drivers: { ReplayDriver }, fromT: number, toT: number)
	for _, d in drivers do
		if d.stepTick ~= nil then
			for t = fromT, toT do
				d.stepTick(t)
			end
		end
	end
end

local function buildCandidate(base: Tape.TapeData, indices: { number }): Tape.TapeData
	local recs: { Tape.TapeRecord } = {}
	for i, idx in indices do
		recs[i] = base.records[idx]
	end
	return Tape.withRecords(base, recs)
end

local Runner = {}

function Runner.replay(source: TapeSource, driver: ReplayDriver, options: ReplayOptions?): ReplayResult
	local tape, opts: ReplayOptions = resolveTape(source), options or {}
	local verify, stopEarly = opts.verifyHashes ~= false, opts.stopOnMismatch ~= false
	local hOpts: Probe.HashOptions = { maxDepth = opts.maxDepth, rejectNaN = opts.rejectNaN }
	local base = opts.baselineDriver
	local drivers: { ReplayDriver } = if base ~= nil then { driver, base } else { driver }

	for _, d in drivers do
		if d.reset ~= nil then
			d.reset(tape.seed, tape.tickRate)
		end
	end

	local mismatches: { ReplayMismatch } = {}
	local replayed, lastTick = 0, nil :: number?

	for i, rec in tape.records do
		if lastTick ~= nil and rec.tick > lastTick then
			stepDrivers(drivers, lastTick, rec.tick - 1)
		end
		lastTick = rec.tick
		for _, d in drivers do
			d.apply(rec, i)
		end
		replayed += 1

		if verify then
			local st = driver.getState()
			local actH = Probe.hash(st, hOpts)
			if actH ~= rec.stateHash then
				local src = opts.expectedStates
				local expSt: unknown = if type(src) == "function"
					then (src :: (number, Tape.TapeRecord) -> unknown)(i, rec)
					elseif src ~= nil then (src :: { [number]: unknown })[i]
					elseif base ~= nil then base.getState()
					else nil
				local hasExp = expSt ~= nil or (base ~= nil and src == nil)
				local diffs = if hasExp then Probe.diff(expSt, st, hOpts) else nil
				if opts.probe ~= nil then
					opts.probe:snapshot(st, { tick = rec.tick, baseline = expSt, hasBaseline = hasExp })
				end
				mismatches[#mismatches + 1] = table.freeze({
					recordIndex = i,
					tick = rec.tick,
					playerIndex = rec.playerIndex,
					eventId = rec.eventId,
					event = rec.event,
					expectedHash = rec.stateHash,
					actualHash = actH,
					diffs = diffs,
				} :: ReplayMismatch)
				if stopEarly then
					break
				end
			end
		end
	end

	if (#mismatches == 0 or not stopEarly) and lastTick ~= nil then
		stepDrivers(drivers, lastTick, lastTick)
	end
	local finalSt = driver.getState()
	return table.freeze({
		ok = #mismatches == 0,
		replayedRecords = replayed,
		finalHash = Probe.hash(finalSt, hOpts),
		finalState = finalSt,
		mismatch = mismatches[1],
		mismatches = table.freeze(mismatches),
	} :: ReplayResult)
end

function Runner.shrink(src: TapeSource, pred: (Tape.TapeData) -> boolean, opts: ShrinkOptions?): ShrinkResult
	local orig, o: ShrinkOptions = resolveTape(src), opts or {}
	local maxA = o.maxAttempts or 1000
	assert(type(maxA) == "number" and maxA >= 1 and maxA < math.huge and maxA % 1 == 0, "Runner: bad maxAttempts")

	local nOrig = #orig.records
	local cur: { number } = {}
	for i = 1, nOrig do
		cur[i] = i
	end
	local tested, attempts, hitLimit = {} :: { [string]: boolean }, 0, false

	local function trySet(indices: { number }): boolean
		local key = table.concat(indices, ",")
		if tested[key] ~= nil then
			return tested[key]
		elseif attempts >= maxA then
			hitLimit = true
			return false
		end
		attempts += 1
		local failed = pred(if #indices == nOrig then orig else buildCandidate(orig, indices)) == true
		tested[key] = failed
		return failed
	end

	local function finish(reproduced: boolean): ShrinkResult
		local t = if #cur == nOrig then orig else buildCandidate(orig, cur)
		return table.freeze({
			reproduced = reproduced,
			hitLimit = hitLimit,
			tape = t,
			encoded = Tape.encode(t),
			attempts = attempts,
			originalCount = nOrig,
			shrunkCount = #t.records,
		} :: ShrinkResult)
	end

	if not trySet(cur) then
		return finish(false)
	elseif #cur > 0 and trySet({}) then
		cur = {}
	end

	local g = 2
	while #cur > 1 and not hitLimit do
		g = math.min(g, #cur)
		local n, reduced = #cur, false
		for pass = 1, if g > 2 then 2 else 1 do
			for part = 1, g do
				local s, e = math.floor((part - 1) * n / g) + 1, math.floor(part * n / g)
				local sub: { number } = {}
				if pass == 1 then
					table.move(cur, s, e, 1, sub)
				else
					table.move(cur, 1, s - 1, 1, sub)
					table.move(cur, e + 1, n, #sub + 1, sub)
				end
				if trySet(sub) then
					cur, g, reduced = sub, if pass == 2 then math.max(g - 1, 2) else 2, true
					break
				end
			end
			if reduced or hitLimit then
				break
			end
		end
		if not reduced and g >= n then
			break
		end
		g = if reduced then g else g * 2
	end

	return finish(true)
end

return table.freeze(Runner)
