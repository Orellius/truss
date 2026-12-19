--!strict

-- Per-key token bucket rate limiter keyed by object reference (such as Player).

local Runtime = require("./Runtime")

type Bucket = {
	tokens: number,
	lastRefill: number,
}

type RateLimitFields<K> = {
	_burst: number,
	_refillPerSec: number,
	_clock: () -> number,
	_buckets: { [unknown]: Bucket },
	read _keyType: ((key: K) -> ())?,
}

local RateLimit = {}
RateLimit.__index = RateLimit

export type RateLimit<K> = typeof(setmetatable({} :: RateLimitFields<K>, RateLimit))

-- Creates a token bucket limiter allowing bursts up to `burst` tokens and
-- refilling at `refillPerSec` tokens per second.
function RateLimit.new<K>(burst: number, refillPerSec: number, clock: (() -> number)?): RateLimit<K>
	assert(
		Runtime.isFiniteNonNegative(burst) and Runtime.isFiniteNonNegative(refillPerSec),
		"RateLimit: burst and refillPerSec must be finite numbers >= 0"
	)
	return setmetatable({
		_burst = burst,
		_refillPerSec = refillPerSec,
		_clock = clock or os.clock,
		_buckets = {} :: { [unknown]: Bucket },
	}, RateLimit)
end

-- Attempts to consume `cost` (default `1`) tokens for `key`.
-- Returns `true` if allowed, or `false` without deducting tokens if empty.
function RateLimit.allow<K>(self: RateLimit<K>, key: K, cost: number?): boolean
	assert(key ~= nil, "RateLimit: key cannot be nil")
	local amount = if cost == nil then 1 else cost
	assert(Runtime.isFiniteNonNegative(amount), "RateLimit: cost must be a finite number >= 0")

	local now = self._clock()
	local bucket = self._buckets[key]
	local available: number

	if bucket ~= nil then
		local elapsed = math.max(0, now - bucket.lastRefill)
		available = math.min(self._burst, bucket.tokens + elapsed * self._refillPerSec)
		bucket.lastRefill = now
	else
		available = self._burst
		bucket = {
			tokens = available,
			lastRefill = now,
		}
		self._buckets[key] = bucket
	end

	if available < amount then
		bucket.tokens = available
		return false
	end

	bucket.tokens = available - amount
	return true
end

-- Removes any stored bucket for `key` (typically called on PlayerRemoving).
function RateLimit.evict<K>(self: RateLimit<K>, key: K)
	self._buckets[key] = nil
end

return table.freeze(RateLimit)
