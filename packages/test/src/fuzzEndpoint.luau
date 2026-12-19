--!strict

-- Adversarial fuzzing harness for `Net` c2s and rpc endpoints. Fails the test
-- if the server handler executes even once on rejected payloads, extra
-- arguments, or burst traffic.

local FakeClock = require("./FakeClock")
local MockTransport = require("./MockTransport")
local Schema = require("@truss/Schema")

export type FuzzHarness = {
	read transport: MockTransport.MockTransport,
	read player: Player,
	read name: string,
	read folder: string?,
	read kind: ("c2s" | "rpc")?,
	read ordered: boolean?,
	read burstCount: number?,
	read clock: FakeClock.FakeClock?,
	read handlerCalls: () -> number,
}

export type EndpointWithSchema = {
	read _schema: Schema.AnySchema,
}

local DEFAULT_FOLDER_NAME = "TrussNet"
local DEFAULT_BURST_COUNT = 250

local function buildDeepTable(depth: number): { [string]: unknown }
	local root: { [string]: unknown } = {}
	local cursor = root
	for _ = 1, depth do
		local nextNode: { [string]: unknown } = {}
		cursor.next = nextNode
		cursor = nextNode
	end
	return root
end

local function buildCyclicTable(): { [string]: unknown }
	local node: { [string]: unknown } = {}
	node.self = node
	return node
end

local function fuzzEndpoint(endpoint: EndpointWithSchema, harness: FuzzHarness)
	local schema = endpoint._schema
	local isRpc = harness.kind == "rpc"
	local baseName = if isRpc then "__truss_rpc_req" else harness.name
	local remoteKey = if harness.folder == nil or harness.folder == DEFAULT_FOLDER_NAME
		then baseName
		else `{harness.folder}\0{baseName}`

	local requestId = 1000
	local sequence = 1

	local function sendCase(label: string, payload: unknown, appendExtra: boolean)
		local before = harness.handlerCalls()
		if harness.clock ~= nil then
			harness.clock:advance(10)
		end

		local args: { unknown } = {}
		local count = 0
		if isRpc then
			requestId += 1
			args[1], args[2], args[3] = harness.name, requestId, payload
			count = 3
		elseif harness.ordered then
			sequence += 1
			args[1], args[2] = sequence, payload
			count = 2
		else
			args[1] = payload
			count = 1
		end

		if appendExtra then
			count += 1
			args[count] = "extra"
		end

		harness.transport:sendRaw(harness.player, remoteKey, table.unpack(args, 1, count))
		assert(harness.handlerCalls() == before, `fuzzEndpoint: handler ran on '{label}'`)
	end

	local samples: { unknown } = {
		0 / 0,
		math.huge,
		-math.huge,
		string.rep("a", 1024),
		"\255\254",
		"\192\175",
		true,
		false,
		42.5,
		"",
		{},
		buffer.create(4),
		function() end,
		{ __unexpected = 1 },
		setmetatable({}, {}),
		{ [1] = 1, [3] = 2 },
		buildDeepTable(24),
		buildCyclicTable(),
	}

	if not schema.check(nil) then
		sendCase("nil", nil, false)
	end

	for index, sample in samples do
		if not schema.check(sample) then
			sendCase(`sample#{index}`, sample, false)
		end
	end

	sendCase("extra_nil", nil, true)
	sendCase("extra_str", "ok", true)

	local beforeBurst = harness.handlerCalls()
	local burstCount = harness.burstCount or DEFAULT_BURST_COUNT
	for index = 1, burstCount do
		local first: unknown = if isRpc then harness.name else "bad"
		harness.transport:sendRaw(harness.player, remoteKey, first, 9000 + index, "bad", "extra")
	end
	assert(harness.handlerCalls() == beforeBurst, "fuzzEndpoint: handler ran during burst")
end

return fuzzEndpoint
